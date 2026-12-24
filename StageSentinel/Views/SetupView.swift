// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 설정 모드 화면입니다. 카메라 미리보기를 보면서 감시 구역을 그리고,
// 노출을 잠그고, 민감도와 서버 주소를 맞춘 뒤 감시를 시작합니다.

import AVFoundation
import SwiftUI
import UIKit

struct SetupView: View {
    @EnvironmentObject private var controller: StageSentinelController

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                previewPane
                    .frame(width: geo.size.width * 0.56)
                settingsPane
                    .frame(width: geo.size.width * 0.44)
            }
        }
        .background(Color(red: 0.07, green: 0.07, blue: 0.08))
        .onAppear {
            controller.enterSetupMode()
        }
    }

    // MARK: - 카메라와 구역 그리기

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("설정 모드 · 카메라")
                .font(.headline)
                .foregroundColor(Color(white: 0.75))
                .padding(.horizontal, 16)
                .padding(.top, 16)

            ZStack {
                CameraPreviewHost(vision: controller.vision)
                ROIDrawOverlay(rois: $controller.settings.rois)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 16)

            Text("화면을 손가락으로 끌어 감시 구역을 그리세요. 최대 3개입니다.")
                .font(.footnote)
                .foregroundColor(Color(white: 0.55))
                .padding(.horizontal, 16)

            HStack {
                Text("구역 \(controller.settings.rois.count)/3")
                    .foregroundColor(Color(white: 0.7))
                Spacer()
                Button("구역 지우기") {
                    controller.settings.rois.removeAll()
                    controller.persistSettings()
                }
                .foregroundColor(Color(red: 0.55, green: 0.75, blue: 0.45))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    // MARK: - 설정 값

    private var settingsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("StageSentinel")
                    .font(.title2.bold())
                    .foregroundColor(Color(white: 0.9))
                Text("깨진 액정 iPad를 공연장 눈·귀로 쓰는 감시 앱입니다.")
                    .font(.footnote)
                    .foregroundColor(Color(white: 0.55))

                statusBlock

                Group {
                    labeledField(title: "웹소켓 서버 주소", text: $controller.settings.serverURL)
                    labeledField(title: "기기 이름 (source)", text: $controller.settings.deviceName)
                }

                HStack {
                    Button("연결 테스트") {
                        controller.testConnection()
                    }
                    .buttonStyle(SetupButtonStyle())
                    Text(controller.connectionTestText)
                        .font(.footnote)
                        .foregroundColor(Color(white: 0.65))
                }

                Divider().background(Color(white: 0.2))

                HStack {
                    Button(controller.vision.exposureLocked ? "노출 잠금 해제" : "노출 잠금") {
                        controller.toggleExposureLock()
                    }
                    .buttonStyle(SetupButtonStyle())

                    Button("기준값 재설정") {
                        controller.recalibrateBaseline()
                    }
                    .buttonStyle(SetupButtonStyle())
                }

                Text(exposureCaption)
                    .font(.footnote)
                    .foregroundColor(Color(white: 0.55))

                sliderRow(title: "암전 민감도", value: $controller.settings.blackoutSensitivity)
                sliderRow(title: "조명 켜짐 민감도", value: $controller.settings.lightOnSensitivity)
                sliderRow(title: "움직임 민감도", value: $controller.settings.motionSensitivity)
                sliderRow(title: "침묵 민감도", value: $controller.settings.silenceSensitivity)
                sliderRow(title: "박수 민감도", value: $controller.settings.applauseSensitivity)
                sliderRow(title: "하울링 민감도", value: $controller.settings.feedbackSensitivity)
                sliderRow(title: "폭음 민감도", value: $controller.settings.suddenNoiseSensitivity)

                labeledSlider(
                    title: "디바운스 \(String(format: "%.1f", controller.settings.debounceSeconds))초",
                    value: $controller.settings.debounceSeconds,
                    range: 0.5...1.0
                )
                labeledSlider(
                    title: "쿨다운 \(String(format: "%.1f", controller.settings.cooldownSeconds))초",
                    value: $controller.settings.cooldownSeconds,
                    range: 3.0...5.0
                )
                labeledSlider(
                    title: "곡 종료 침묵 \(String(format: "%.1f", controller.settings.songEndSilenceSeconds))초",
                    value: $controller.settings.songEndSilenceSeconds,
                    range: 1.5...5.0
                )

                Button("감시 시작") {
                    controller.persistSettings()
                    controller.startMonitoring()
                }
                .buttonStyle(StartButtonStyle())
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .padding(16)
        }
        .onChange(of: controller.settings) { _ in
            controller.persistSettings()
        }
    }

    private var statusBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("카메라: \(controller.vision.statusText)")
            Text("마이크: \(controller.audio.statusText)")
            Text("서버: \(controller.socket.state.rawValue)")
            Text(String(format: "밝기 %.0f · 소리 %.1f dB", controller.vision.lastLuma, controller.audio.lastRmsDb))
        }
        .font(.footnote)
        .foregroundColor(Color(white: 0.7))
    }

    private var exposureCaption: String {
        let shutter = controller.vision.currentShutterSeconds
        let iso = controller.vision.currentISO
        if controller.vision.exposureLocked {
            return String(format: "잠금 ISO %.0f · 셔터 1/%.0f초", iso, shutter > 0 ? 1.0 / shutter : 0)
        }
        return "기준 화면을 맞춘 뒤 노출 잠금을 누르세요. 자동 노출은 꺼져 있습니다."
    }

    private func labeledField(title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(Color(white: 0.55))
            TextField(title, text: text)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .padding(8)
                .background(Color(white: 0.12))
                .cornerRadius(6)
                .foregroundColor(Color(white: 0.9))
        }
    }

    private func sliderRow(title: String, value: Binding<Double>) -> some View {
        labeledSlider(title: title, value: value, range: 0...1)
    }

    private func labeledSlider(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundColor(Color(white: 0.6))
            Slider(value: value, in: range)
                .tint(Color(red: 0.35, green: 0.62, blue: 0.32))
        }
    }
}

// MARK: - 미리보기 호스트

/// UIKit 뷰에 카메라 미리보기 레이어를 붙입니다.
struct CameraPreviewHost: UIViewRepresentable {
    let vision: VisionSensorManager

    func makeUIView(context: Context) -> PreviewAttachView {
        let view = PreviewAttachView()
        view.backgroundColor = .black
        view.onLayout = { [weak vision] host in
            vision?.attachPreview(to: host)
            vision?.layoutPreview()
        }
        return view
    }

    func updateUIView(_ uiView: PreviewAttachView, context: Context) {
        vision.layoutPreview()
    }

    static func dismantleUIView(_ uiView: PreviewAttachView, coordinator: Coordinator) {
        // 뷰가 사라질 때 미리보기 레이어를 계층에서 완전히 뗍니다.
        coordinator.vision.detachPreview()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(vision: vision)
    }

    final class Coordinator {
        let vision: VisionSensorManager
        init(vision: VisionSensorManager) {
            self.vision = vision
        }
    }
}

final class PreviewAttachView: UIView {
    var onLayout: ((UIView) -> Void)?
    private var attached = false

    override func layoutSubviews() {
        super.layoutSubviews()
        if !attached, bounds.width > 1, bounds.height > 1 {
            attached = true
            onLayout?(self)
        } else {
            // 회전 등으로 크기만 바뀔 때 레이어 크기를 맞춥니다.
            layer.sublayers?.forEach { sub in
                if sub is AVCaptureVideoPreviewLayer {
                    sub.frame = bounds
                }
            }
        }
    }
}

// MARK: - 구역 그리기

/// 미리보기 위에서 끌어 사각형을 그립니다. 좌표는 0~1 비율로 저장합니다.
struct ROIDrawOverlay: View {
    @Binding var rois: [NormalizedRect]
    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(Array(rois.enumerated()), id: \.element.id) { index, roi in
                    let rect = CGRect(
                        x: roi.x * geo.size.width,
                        y: roi.y * geo.size.height,
                        width: roi.width * geo.size.width,
                        height: roi.height * geo.size.height
                    )
                    Rectangle()
                        .stroke(Color(red: 0.4, green: 0.75, blue: 0.4), lineWidth: 2)
                        .background(Color(red: 0.2, green: 0.45, blue: 0.2).opacity(0.18))
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                    Text("구역 \(index + 1)")
                        .font(.caption2)
                        .foregroundColor(Color(red: 0.55, green: 0.85, blue: 0.5))
                        .position(x: rect.minX + 28, y: rect.minY + 12)
                }

                if let start = dragStart, let current = dragCurrent {
                    let rect = CGRect(
                        x: min(start.x, current.x),
                        y: min(start.y, current.y),
                        width: abs(current.x - start.x),
                        height: abs(current.y - start.y)
                    )
                    Rectangle()
                        .stroke(Color.yellow.opacity(0.8), lineWidth: 1)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        if dragStart == nil {
                            dragStart = value.startLocation
                        }
                        dragCurrent = value.location
                    }
                    .onEnded { value in
                        defer {
                            dragStart = nil
                            dragCurrent = nil
                        }
                        guard rois.count < 3 else { return }
                        let start = value.startLocation
                        let end = value.location
                        let nx = min(start.x, end.x) / max(geo.size.width, 1)
                        let ny = min(start.y, end.y) / max(geo.size.height, 1)
                        let nw = abs(end.x - start.x) / max(geo.size.width, 1)
                        let nh = abs(end.y - start.y) / max(geo.size.height, 1)
                        let rect = NormalizedRect(x: nx, y: ny, width: nw, height: nh).clamped()
                        if rect.isUsable {
                            rois.append(rect)
                        }
                    }
            )
        }
    }
}

// MARK: - 버튼 모양

struct SetupButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(white: configuration.isPressed ? 0.18 : 0.14))
            .foregroundColor(Color(white: 0.85))
            .cornerRadius(6)
    }
}

struct StartButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color(red: 0.22, green: 0.42, blue: 0.22).opacity(configuration.isPressed ? 0.7 : 1))
            .foregroundColor(Color(white: 0.95))
            .cornerRadius(8)
    }
}
