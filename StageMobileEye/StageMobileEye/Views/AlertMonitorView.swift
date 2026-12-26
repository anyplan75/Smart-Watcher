//
//  AlertMonitorView.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  기본 대기 화면입니다. 허브가 보낸 경보(MOBILE_ALERT)를 최신순으로 보여 줍니다.
//  - 목록에는 요약(summary)과 문맥(큐 번호, 구역)만 보입니다. 사진은 내려받지 않습니다.
//  - 카드를 눌렀을 때만 사진(snapshot_url)을 내려받아 크게 보여 줍니다.
//  - 진동과 이어폰 음성 안내는 AppModel 이 경보를 받는 즉시 처리합니다.
//

import SwiftUI

struct AlertMonitorView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var socket: MobileSocketClient
    @EnvironmentObject private var feedback: HapticAndAudioManager
    @State private var selected: ReceivedAlert?
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ConnectionBar(state: socket.linkState, url: socket.connectedURL, earphone: feedback.earphoneConnected)
                if model.alerts.isEmpty {
                    emptyState
                } else {
                    List(model.alerts) { alert in
                        Button {
                            selected = alert
                        } label: {
                            AlertRow(alert: alert)
                        }
                        .listRowBackground(Color.black)
                    }
                    .listStyle(.plain)
                }
            }
            .background(Color.black)
            .navigationTitle("현장 알림")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("허브 주소 설정")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("비우기") {
                        model.clearAlerts()
                    }
                    .disabled(model.alerts.isEmpty)
                }
            }
            .sheet(item: $selected) { alert in
                AlertDetailView(alert: alert)
            }
            .sheet(isPresented: $showSettings) {
                HubSettingsView()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.shield")
                .font(.system(size: 52))
                .foregroundStyle(.green)
            Text("대기 중")
                .font(.title2.bold())
            Text("경보가 오면 진동으로 알려 드립니다.\n이어폰을 끼면 음성 안내도 들립니다.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

// MARK: - 연결 상태 줄

struct ConnectionBar: View {
    let state: HubLinkState
    let url: URL?
    let earphone: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
            Text(state.label)
                .font(.subheadline.bold())
            if let host = url?.host {
                Text(host)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Label(earphone ? "음성" : "무음", systemImage: earphone ? "headphones" : "speaker.slash")
                .font(.caption)
                .foregroundStyle(earphone ? .green : .secondary)
                .accessibilityLabel(earphone ? "이어폰 연결됨, 음성 안내 켬" : "이어폰 없음, 진동과 화면만")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(white: 0.1))
    }

    private var color: Color {
        switch state {
        case .connected(.primary): return .green
        case .connected(.secondary): return .orange
        case .connecting: return .yellow
        case .idle, .offline: return .red
        }
    }
}

// MARK: - 목록 한 줄

struct AlertRow: View {
    let alert: ReceivedAlert

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SeverityTag(severity: alert.payload.severity)
            VStack(alignment: .leading, spacing: 4) {
                Text(alert.payload.summary)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(contextLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                Text(alert.receivedAt, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if alert.payload.snapshot_url != nil {
                    Image(systemName: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("사진 있음")
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var contextLine: String {
        let context = alert.payload.context
        let zone = context.camera_zone.isEmpty ? "구역 미지정" : context.camera_zone
        let cue = context.cue_number.isEmpty || context.cue_number == "-" ? "미지정" : context.cue_number
        return "큐 \(cue) · \(zone)"
    }
}

struct SeverityTag: View {
    let severity: AlertSeverity

    var body: some View {
        Text(severity.label)
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.25))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private var color: Color {
        switch severity {
        case .critical: return .red
        case .warning: return .orange
        case .info: return .blue
        }
    }
}

// MARK: - 자세히 보기

struct AlertDetailView: View {
    let alert: ReceivedAlert
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        SeverityTag(severity: alert.payload.severity)
                        Text(alert.receivedAt, style: .time)
                            .foregroundStyle(.secondary)
                    }
                    Text(alert.payload.summary)
                        .font(.title2.bold())
                    Text(alert.payload.tts_briefing)
                        .foregroundStyle(.secondary)

                    SnapshotImageView(url: alert.snapshotURL)

                    VStack(alignment: .leading, spacing: 8) {
                        detailRow("큐 번호", alert.payload.context.cue_number)
                        detailRow("구역", alert.payload.context.camera_zone)
                        detailRow("조명", alert.payload.context.lighting_state)
                        detailRow("음향", alert.payload.context.audio_state)
                        detailRow("사건 번호", alert.payload.ref_event_id)
                    }
                    .padding()
                    .background(Color(white: 0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .padding()
            }
            .background(Color.black)
            .navigationTitle("경보 자세히")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("닫기") { dismiss() }
                }
            }
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value.isEmpty ? "-" : value)
                .textSelection(.enabled)
        }
        .font(.subheadline)
    }
}

/// 카드를 눌렀을 때만 사진을 내려받습니다. 두 손가락으로 키우고, 두 번 탭하면 원래 크기로 돌아갑니다.
struct SnapshotImageView: View {
    let url: URL?
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(scale)
                            .gesture(
                                MagnificationGesture()
                                    .onChanged { value in scale = min(max(baseScale * value, 1), 4) }
                                    .onEnded { _ in baseScale = scale }
                            )
                            .onTapGesture(count: 2) {
                                scale = 1
                                baseScale = 1
                            }
                    case .failure:
                        placeholder("사진을 불러오지 못했습니다.\n허브에서 이미 지웠을 수 있습니다.")
                    case .empty:
                        ProgressView("사진 내려받는 중")
                            .frame(maxWidth: .infinity, minHeight: 200)
                    @unknown default:
                        placeholder("사진을 표시할 수 없습니다.")
                    }
                }
            } else {
                placeholder("이 경보에는 사진이 없습니다.")
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 120)
            .background(Color(white: 0.12))
    }
}

// MARK: - 허브 주소 설정

struct HubSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.primaryURL) private var primaryURL = SettingsDefault.primaryURL
    @AppStorage(SettingsKey.secondaryURL) private var secondaryURL = SettingsDefault.secondaryURL
    @AppStorage(SettingsKey.deviceName) private var deviceName = SettingsDefault.deviceName
    @AppStorage(SettingsKey.pocketMode) private var pocketMode = SettingsDefault.pocketMode

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    urlField("ws://192.168.0.10:8080/mobile", text: $primaryURL)
                } header: {
                    Text("1순위 · 현장 로컬망")
                } footer: {
                    validity(primaryURL, required: true)
                }
                Section {
                    urlField("ws://100.x.x.x:8080/mobile", text: $secondaryURL)
                } header: {
                    Text("2순위 · 외부 사설망 (Tailscale 등)")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        validity(secondaryURL, required: false)
                        Text("1순위가 2초 안에 답이 없으면 2순위로 바꿉니다. 1순위가 살아나면 다시 돌아갑니다. 이름 주소를 쓰면 wss:// 로 적습니다.")
                    }
                }
                Section("이 iPhone 이름") {
                    TextField("iphone_stage_eye_01", text: $deviceName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    Toggle("주머니 대기 모드", isOn: $pocketMode)
                } footer: {
                    Text("화면 자동 잠금을 막고, 주머니에 넣으면 근접 센서로 화면만 끕니다. 앱이 앞에 있어야 경보를 받을 수 있습니다.")
                }
            }
            .navigationTitle("허브 연결")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("저장") {
                        model.applySettings()
                        model.setForeground(true)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("취소") { dismiss() }
                }
            }
        }
    }

    private func urlField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.body.monospaced())
    }

    @ViewBuilder
    private func validity(_ raw: String, required: Bool) -> some View {
        if raw.trimmingCharacters(in: .whitespaces).isEmpty {
            Text(required ? "주소를 넣어 주세요." : "비워 두면 1순위만 씁니다.")
        } else if MobileSocketClient.parseURL(raw) == nil {
            Text("ws:// 또는 wss:// 로 시작해야 합니다.").foregroundStyle(.red)
        }
    }
}
