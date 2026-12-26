//
//  StageMobileEyeApp.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  StageMobileEye — 공연장 스태프가 주머니에 넣고 다니는 iPhone 보조 앱입니다.
//  허브(SensorHubModule)의 경보를 진동·이어폰 음성·화면으로 알려 주고,
//  필요할 때만 사진 한 장으로 스팟 체크를 요청합니다.
//  알림 확인과 수동 스팟 체크 전용이며, 음향·조명·영상 장비를 제어하지 않습니다.
//

import SwiftUI
import UIKit

/// 저장되는 설정 이름
enum SettingsKey {
    static let primaryURL = "hub.primary"
    static let secondaryURL = "hub.secondary"
    static let deviceName = "device.name"
    static let pocketMode = "pocket.mode"
}

/// 처음 설치했을 때의 기본 설정. 비밀 값은 없습니다.
enum SettingsDefault {
    static let primaryURL = "ws://192.168.0.10:8080/mobile"
    static let secondaryURL = ""
    static let deviceName = "iphone_stage_eye_01"
    static let pocketMode = true
}

/// 화면 전체가 함께 쓰는 상태입니다. 경보 목록과 스팟 체크 결과를 들고 있습니다.
@MainActor
final class AppModel: ObservableObject {
    /// 목록에 남기는 최대 경보 수
    static let maxAlerts = 100
    /// 허브는 8초 안에 답합니다. 연결이 끊겨 답이 아예 안 오면 이 시간 뒤에 안내합니다.
    static let spotResponseGiveUp: TimeInterval = 15

    @Published private(set) var alerts: [ReceivedAlert] = []
    @Published var unreadCount = 0
    @Published private(set) var spotResult: SpotCheckResPayload?
    @Published private(set) var pendingSpotId: String?
    @Published var bannerVisible = false

    let socket = MobileSocketClient()
    let feedback = HapticAndAudioManager()
    let camera = SpotCameraManager()
    let voice = VoiceQueryRecorder()

    private var giveUpTask: Task<Void, Never>?

    init() {
        socket.onAlert = { [weak self] payload, hubURL in
            self?.receive(alert: payload, hubURL: hubURL)
        }
        socket.onSpotResult = { [weak self] payload in
            self?.receive(spotResult: payload)
        }
        applySettings()
        socket.start()
    }

    /// 저장된 주소를 연결에 반영합니다.
    func applySettings() {
        let defaults = UserDefaults.standard
        socket.configure(
            primary: defaults.string(forKey: SettingsKey.primaryURL) ?? SettingsDefault.primaryURL,
            secondary: defaults.string(forKey: SettingsKey.secondaryURL) ?? SettingsDefault.secondaryURL,
            deviceName: defaults.string(forKey: SettingsKey.deviceName) ?? SettingsDefault.deviceName
        )
    }

    // MARK: - 경보

    private func receive(alert: MobileAlertPayload, hubURL: URL?) {
        // 같은 사건이 두 망으로 겹쳐 와도 한 번만 알립니다.
        guard !alerts.contains(where: { $0.payload.ref_event_id == alert.ref_event_id && $0.payload.severity == alert.severity }) else {
            return
        }
        let item = ReceivedAlert(
            id: "\(alert.ref_event_id)_\(alert.severity.rawValue)",
            payload: alert,
            receivedAt: Date(),
            hubURL: hubURL
        )
        alerts.insert(item, at: 0)
        if alerts.count > Self.maxAlerts {
            alerts.removeLast(alerts.count - Self.maxAlerts)
        }
        unreadCount += 1
        feedback.announce(alert: alert)
    }

    func clearAlerts() {
        alerts.removeAll()
        unreadCount = 0
    }

    // MARK: - 스팟 체크

    func spotCheckSent(id: String) {
        pendingSpotId = id
        spotResult = nil
        bannerVisible = true
        giveUpTask?.cancel()
        giveUpTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.spotResponseGiveUp * 1_000_000_000))
            guard !Task.isCancelled, let self, self.pendingSpotId == id else { return }
            self.receive(spotResult: SpotCheckResPayload(
                ref_id: id,
                status: .unclear,
                summary: "응답 없음, 육안 확인 필요",
                tts_briefing: "허브 응답이 없습니다. 육안으로 직접 확인해 주세요."
            ))
        }
    }

    private func receive(spotResult result: SpotCheckResPayload) {
        // 이미 포기했거나 다른 요청의 늦은 답이면 배너만 바꾸지 않습니다.
        if let pendingSpotId, pendingSpotId != result.ref_id {
            return
        }
        giveUpTask?.cancel()
        pendingSpotId = nil
        spotResult = result
        bannerVisible = true
        feedback.announce(spotResult: result)
    }

    func dismissBanner() {
        bannerVisible = false
        if pendingSpotId == nil {
            spotResult = nil
        }
    }

    // MARK: - 주머니 대기

    /// 앞에 있을 때 화면 자동 잠금을 막고, 근접 센서로 주머니 속에서는 화면만 끕니다.
    /// 앱이 계속 앞에 있어야 웹소켓이 살아 있어 경보를 받을 수 있습니다.
    func setForeground(_ active: Bool) {
        let pocket = UserDefaults.standard.object(forKey: SettingsKey.pocketMode) as? Bool ?? SettingsDefault.pocketMode
        UIApplication.shared.isIdleTimerDisabled = active && pocket
        UIDevice.current.isProximityMonitoringEnabled = active && pocket
        if active {
            socket.checkNow()
        } else {
            camera.stop()
        }
    }
}

@main
struct StageMobileEyeApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.socket)
                .environmentObject(model.feedback)
                .environmentObject(model.camera)
                .environmentObject(model.voice)
                .preferredColorScheme(.dark)
        }
    }
}

/// 두 화면(알림, 스팟 체크)과 맨 위 결과 배너를 묶습니다.
struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            AlertMonitorView()
                .tabItem { Label("알림", systemImage: "bell.badge") }
                .badge(model.unreadCount)
                .tag(0)
            SpotCheckView(isActive: tab == 1)
                .tabItem { Label("스팟 체크", systemImage: "camera.viewfinder") }
                .tag(1)
        }
        .overlay(alignment: .top) {
            if model.bannerVisible {
                SpotResultBanner()
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.bannerVisible)
        .onChange(of: tab) { newTab in
            if newTab == 0 {
                model.unreadCount = 0
            }
        }
        .onChange(of: model.alerts.count) { _ in
            if tab == 0 {
                model.unreadCount = 0
            }
        }
        .onChange(of: scenePhase) { phase in
            model.setForeground(phase == .active)
        }
        .onAppear {
            model.setForeground(true)
        }
    }
}
