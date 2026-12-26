//
//  SpotCheckView.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  수동 스팟 체크 화면입니다. 한 손 엄지로 누르기 쉽게 큰 원형 버튼을 아래에 둡니다.
//  - 한 번 탭: 바로 찍어 기본 질의 「현재 상태와 이상 여부 확인」으로 보냅니다.
//  - 길게 누르기: 누르는 동안 음성 질의를 받아쓰고, 손을 떼면 사진과 함께 보냅니다.
//  - 위치 칩(무대 좌측, 앰프랙, 조명 트러스, 객석)이 location_hint 로 갑니다.
//  - 이 화면이 보일 때나 버튼을 누를 때만 카메라를 켜고, 보내자마자 끕니다.
//    30초 동안 아무것도 안 하면 카메라를 저절로 끕니다.
//

import AVFoundation
import SwiftUI

struct SpotCheckView: View {
    /// 지금 이 탭이 보이는지. 보일 때만 카메라를 켭니다.
    let isActive: Bool

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var socket: MobileSocketClient
    @EnvironmentObject private var camera: SpotCameraManager
    @EnvironmentObject private var voice: VoiceQueryRecorder

    /// 길게 누르기로 보는 시간(초)
    private static let longPressSeconds: Double = 0.45
    /// 아무 조작이 없으면 카메라를 끄는 시간(초)
    private static let idleOffSeconds: Double = 30

    @State private var location = spotLocationTags[0]
    @GestureState private var isTouching = false
    @State private var pressing = false
    @State private var longPressMode = false
    @State private var longPressTask: Task<Void, Never>?
    @State private var idleTask: Task<Void, Never>?
    @State private var busy = false
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 16) {
            preview
                .frame(maxWidth: .infinity)
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.top, 8)

            locationChips

            statusText
                .frame(minHeight: 44)

            Spacer(minLength: 0)

            captureButton

            Text("탭: 바로 확인 · 길게 누르기: 말로 묻기")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 16)
        .background(Color.black)
        .onChange(of: isActive) { active in
            if active {
                turnCameraOn()
            } else {
                turnCameraOff()
            }
        }
        .onChange(of: isTouching) { touching in
            if touching {
                pressBegan()
            } else if pressing {
                pressEnded()
            }
        }
        .onAppear {
            if isActive { turnCameraOn() }
        }
        .onDisappear {
            turnCameraOff()
        }
    }

    // MARK: - 화면 조각

    @ViewBuilder
    private var preview: some View {
        if let session = camera.session {
            CameraPreviewView(session: session)
        } else {
            ZStack {
                Color(white: 0.1)
                VStack(spacing: 8) {
                    Image(systemName: camera.isRunning ? "camera.fill" : "camera")
                        .font(.system(size: 36))
                    Text(camera.isRunning ? "시뮬레이터: 시험 사진으로 촬영합니다" : "카메라 꺼짐\n버튼을 누르면 켜서 찍습니다")
                        .multilineTextAlignment(.center)
                        .font(.subheadline)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private var locationChips: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            ForEach(spotLocationTags, id: \.self) { tag in
                Button {
                    location = tag
                    resetIdleTimer()
                } label: {
                    Text(tag)
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(location == tag ? Color.accentColor : Color(white: 0.16))
                        .foregroundStyle(location == tag ? Color.black : Color.primary)
                        .clipShape(Capsule())
                }
                .accessibilityAddTraits(location == tag ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private var statusText: some View {
        if !socket.linkState.isConnected {
            Text("허브에 연결되지 않아 보낼 수 없습니다.")
                .foregroundStyle(.red)
        } else if voice.isRecording {
            Text(voice.transcript.isEmpty ? "듣고 있습니다…" : "“\(voice.transcript)”")
                .font(.headline)
                .multilineTextAlignment(.center)
        } else if busy {
            ProgressView("찍어서 보내는 중")
        } else if model.pendingSpotId != nil {
            ProgressView("분석 중 (최대 8초)")
        } else if let notice {
            Text(notice)
                .foregroundStyle(.orange)
                .multilineTextAlignment(.center)
        } else if let voiceNotice = voice.notice {
            Text(voiceNotice)
                .foregroundStyle(.orange)
                .multilineTextAlignment(.center)
        }
    }

    private var captureButton: some View {
        let enabled = socket.linkState.isConnected && !busy
        return ZStack {
            Circle()
                .fill(longPressMode ? Color.red : (enabled ? Color.white : Color.gray))
                .frame(width: 132, height: 132)
            Circle()
                .stroke(Color.white.opacity(0.6), lineWidth: 6)
                .frame(width: 152, height: 152)
            Image(systemName: longPressMode ? "mic.fill" : "camera.viewfinder")
                .font(.system(size: 44, weight: .bold))
                .foregroundStyle(longPressMode ? Color.white : Color.black)
        }
        .scaleEffect(pressing ? 0.94 : 1)
        .animation(.easeOut(duration: 0.12), value: pressing)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($isTouching) { _, state, _ in
                    state = true
                },
            including: enabled ? .all : .none
        )
        .accessibilityElement()
        .accessibilityLabel("스팟 체크 촬영")
        .accessibilityHint("한 번 누르면 바로 확인하고, 길게 누르면 말로 물을 수 있습니다")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            Task { await sendSpotCheck(query: defaultSpotQuery) }
        }
    }

    // MARK: - 누르기 처리

    private func pressBegan() {
        guard !busy else { return }
        pressing = true
        longPressMode = false
        resetIdleTimer()
        longPressTask?.cancel()
        longPressTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.longPressSeconds * 1_000_000_000))
            guard !Task.isCancelled, pressing else { return }
            longPressMode = true
            model.feedback.playWarning()
            await voice.begin()
        }
    }

    /// 손을 떼거나 누르기가 취소되면 부릅니다.
    private func pressEnded() {
        let wasLong = longPressMode
        pressing = false
        longPressMode = false
        longPressTask?.cancel()
        longPressTask = nil
        Task { @MainActor in
            var query = defaultSpotQuery
            if wasLong {
                let spoken = await voice.finish()
                if !spoken.isEmpty {
                    query = spoken
                }
            }
            await sendSpotCheck(query: query)
        }
    }

    /// 사진을 찍어 보낸 뒤 바로 카메라를 끕니다.
    private func sendSpotCheck(query: String) async {
        guard !busy else { return }
        guard socket.linkState.isConnected else {
            notice = "허브에 연결되지 않아 보낼 수 없습니다."
            return
        }
        busy = true
        notice = nil
        defer {
            busy = false
            camera.stop()
            idleTask?.cancel()
        }
        do {
            let imageBase64 = try await camera.captureBase64()
            guard let id = socket.sendSpotCheck(locationHint: location, queryText: query, imageBase64: imageBase64) else {
                notice = "보내지 못했습니다. 연결을 확인해 주세요."
                return
            }
            model.spotCheckSent(id: id)
        } catch {
            notice = error.localizedDescription
        }
    }

    // MARK: - 카메라 켜고 끄기

    private func turnCameraOn() {
        Task { @MainActor in
            do {
                try await camera.start()
                resetIdleTimer()
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private func turnCameraOff() {
        idleTask?.cancel()
        idleTask = nil
        longPressTask?.cancel()
        if voice.isRecording {
            Task { _ = await voice.finish() }
        }
        pressing = false
        longPressMode = false
        camera.stop()
    }

    private func resetIdleTimer() {
        idleTask?.cancel()
        idleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.idleOffSeconds * 1_000_000_000))
            guard !Task.isCancelled, !busy, !pressing else { return }
            camera.stop()
        }
    }
}

// MARK: - 결과 배너 (앱 맨 위)

/// SPOT_CHECK_RES 를 받으면 어느 화면에 있든 맨 위에 보여 줍니다. 누르면 닫힙니다.
struct SpotResultBanner: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            model.dismissBanner()
        } label: {
            HStack(spacing: 12) {
                if let result = model.spotResult {
                    Image(systemName: icon(result.status))
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.status.label)
                            .font(.caption.bold())
                        Text(result.summary)
                            .font(.headline)
                            .lineLimit(2)
                    }
                } else {
                    ProgressView()
                        .tint(.white)
                    Text("스팟 체크 분석 중…")
                        .font(.headline)
                }
                Spacer()
                Image(systemName: "xmark")
                    .font(.footnote.bold())
                    .opacity(0.7)
            }
            .foregroundStyle(.white)
            .padding(14)
            .background(color.opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(radius: 8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.spotResult.map { "\($0.status.label), \($0.summary)" } ?? "스팟 체크 분석 중")
    }

    private var color: Color {
        switch model.spotResult?.status {
        case .normal: return .green
        case .issueFound: return .red
        case .unclear: return .orange
        case nil: return Color(white: 0.25)
        }
    }

    private func icon(_ status: SpotCheckStatus) -> String {
        switch status {
        case .normal: return "checkmark.circle.fill"
        case .issueFound: return "exclamationmark.triangle.fill"
        case .unclear: return "questionmark.circle.fill"
        }
    }
}

// MARK: - 카메라 미리보기

/// AVCaptureSession 을 화면에 그려 주는 얇은 포장입니다.
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            // layerClass 를 위에서 바꿨으므로 항상 이 종류입니다.
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}
