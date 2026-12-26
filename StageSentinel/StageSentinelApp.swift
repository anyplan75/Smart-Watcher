// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 앱의 시작점입니다. 설정 모드와 감시 모드를 바꾸고,
// 카메라·마이크·필터·웹소켓을 한곳에서 연결합니다.

import Combine
import SwiftUI
import UIKit

@main
struct StageSentinelApp: App {
    @StateObject private var controller = StageSentinelController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(controller)
                .preferredColorScheme(.dark)
        }
    }
}

/// 설정 화면과 감시 화면을 바꿉니다.
struct RootView: View {
    @EnvironmentObject private var controller: StageSentinelController

    var body: some View {
        Group {
            if controller.isMonitoring {
                ActiveMonitorView()
            } else {
                SetupView()
            }
        }
        .onAppear {
            controller.boot()
        }
    }
}

/// 앱 전체를 지휘합니다. 센서 측정값을 필터에 넣고, 통과한 사건만 서버로 보냅니다.
@MainActor
final class StageSentinelController: ObservableObject {
    @Published var settings: SensorSettings
    @Published var isMonitoring = false
    @Published var isPaused = false
    @Published var recentLogs: [EventLogItem] = []
    @Published var connectionTestText = ""
    @Published var thermalText = "NOMINAL"
    @Published var batteryText = "-"

    let vision = VisionSensorManager()
    let audio = AudioSensorManager()
    let filter = EventFilterEngine()
    let socket = WebSocketClient()

    private var pauseWork: DispatchWorkItem?
    private var statusTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private var didBoot = false

    init() {
        settings = SettingsStore.load()
        wireSensors()
        wireSocket()
        observeChildChanges()
    }

    /// 앱이 처음 켜질 때 권한과 센서를 준비합니다.
    func boot() {
        guard !didBoot else { return }
        didBoot = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        applySettingsToEngines()
        vision.prepare()
        audio.prepare()
        vision.start()
        audio.start()
        refreshDeviceStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshDeviceStatus()
            }
        }
    }

    func persistSettings() {
        settings = settings.sanitized()
        SettingsStore.save(settings)
        applySettingsToEngines()
    }

    func enterSetupMode() {
        vision.setAnalyzing(true)
        audio.setAnalyzing(true)
        vision.start()
        audio.start()
    }

    /// 노출 잠금 버튼을 처리합니다.
    func toggleExposureLock() {
        if vision.exposureLocked {
            vision.unlockExposure()
            settings.exposureLocked = false
        } else {
            vision.lockCurrentExposure()
            settings.exposureLocked = true
        }
        persistSettings()
    }

    /// 현재 밝기와 배경 소음으로 기준을 다시 잡습니다.
    func recalibrateBaseline() {
        let updated = filter.recalibrateBaseline(
            currentLuma: vision.lastLuma,
            currentNoiseDb: audio.lastRmsDb
        )
        settings.baselineLuma = updated.baselineLuma
        settings.baselineNoiseDb = updated.baselineNoiseDb
        persistSettings()
    }

    func testConnection() {
        persistSettings()
        connectionTestText = "연결 확인 중..."
        socket.configure(urlString: settings.serverURL, sourceName: settings.deviceName)
        socket.testConnection(urlString: settings.serverURL) { [weak self] ok, text in
            DispatchQueue.main.async {
                self?.connectionTestText = text
                _ = ok
            }
        }
    }

    /// 감시 모드로 들어갑니다. 미리보기 레이어는 완전히 제거합니다.
    func startMonitoring() {
        persistSettings()
        vision.detachPreview()
        isMonitoring = true
        isPaused = false
        filter.setPaused(false)
        vision.setAnalyzing(true)
        audio.setAnalyzing(true)
        vision.start()
        audio.start()
        socket.configure(urlString: settings.serverURL, sourceName: settings.deviceName)
        socket.heartbeatProvider = { [weak self] in
            self?.makeHeartbeat() ?? HeartbeatPayload(
                status: MonitorStatus.active.rawValue,
                battery_pct: 0,
                is_charging: false,
                thermal_state: ThermalLabel.nominal.rawValue,
                fps: 0
            )
        }
        socket.connect()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func returnToSetup() {
        pauseWork?.cancel()
        socket.disconnect()
        isMonitoring = false
        isPaused = false
        filter.setPaused(false)
        UIApplication.shared.isIdleTimerDisabled = false
        vision.start()
        audio.start()
        vision.setAnalyzing(true)
        audio.setAnalyzing(true)
    }

    func togglePauseFromUI() {
        if isPaused {
            resumeDetection()
        } else {
            pauseDetection(durationSec: nil)
        }
    }

    /// 서버 COMMAND 또는 화면에서 감지를 멈춥니다.
    func pauseDetection(durationSec: Double?) {
        isPaused = true
        filter.setPaused(true)
        vision.setAnalyzing(false)
        audio.setAnalyzing(false)
        pauseWork?.cancel()
        if let durationSec, durationSec > 0 {
            let work = DispatchWorkItem { [weak self] in
                self?.resumeDetection()
            }
            pauseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + durationSec, execute: work)
        }
    }

    func resumeDetection() {
        pauseWork?.cancel()
        pauseWork = nil
        isPaused = false
        filter.setPaused(false)
        vision.setAnalyzing(true)
        audio.setAnalyzing(true)
    }

    // MARK: - 연결

    private func wireSensors() {
        vision.onMetrics = { [weak self] metrics in
            self?.filter.ingestVision(metrics)
        }
        audio.onMetrics = { [weak self] metrics in
            self?.filter.ingestAudio(metrics)
        }
        filter.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                self?.handleFilteredEvent(event)
            }
        }
    }

    private func wireSocket() {
        socket.onAck = { [weak self] ack in
            self?.markAck(ack)
        }
        socket.onCommand = { [weak self] command in
            self?.handleCommand(command)
        }
        socket.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
    }

    private func observeChildChanges() {
        vision.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
        audio.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
    }

    private func applySettingsToEngines() {
        vision.apply(settings: settings)
        audio.apply(settings: settings)
        filter.apply(settings: settings)
        socket.configure(urlString: settings.serverURL, sourceName: settings.deviceName)
        if settings.exposureLocked {
            vision.lockCurrentExposure()
        }
    }

    private func handleFilteredEvent(_ event: FilteredEvent) {
        if event.code == .songEndSilence {
            audio.markSongEnded()
        }
        // 연결이 없으면 큐에 쌓지 않고 버립니다.
        guard let eventId = socket.sendEvent(event) else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let item = EventLogItem(
            id: eventId,
            timeText: formatter.string(from: Date()),
            code: event.code.rawValue,
            message: event.message,
            acked: false,
            accepted: nil
        )
        recentLogs.insert(item, at: 0)
        if recentLogs.count > 12 {
            recentLogs = Array(recentLogs.prefix(12))
        }
    }

    private func markAck(_ ack: AckPayload) {
        guard let index = recentLogs.firstIndex(where: { $0.id == ack.ref_id }) else { return }
        recentLogs[index].acked = true
        recentLogs[index].accepted = ack.accepted
    }

    private func handleCommand(_ payload: CommandPayload) {
        guard let action = CommandAction(rawValue: payload.action) else { return }
        switch action {
        case .pauseDetection:
            pauseDetection(durationSec: payload.params?.duration_sec)
        case .resumeDetection:
            resumeDetection()
        case .recalibrateBaseline:
            recalibrateBaseline()
        }
    }

    private func makeHeartbeat() -> HeartbeatPayload {
        let device = UIDevice.current
        let level = device.batteryLevel
        let pct: Int
        if level < 0 {
            pct = 0
        } else {
            pct = Int((level * 100).rounded())
        }
        let charging = device.batteryState == .charging || device.batteryState == .full
        let thermal = ThermalLabel.from(ProcessInfo.processInfo.thermalState)
        return HeartbeatPayload(
            status: (isPaused ? MonitorStatus.paused : MonitorStatus.active).rawValue,
            battery_pct: pct,
            is_charging: charging,
            thermal_state: thermal.rawValue,
            fps: vision.measuredFPS
        )
    }

    private func refreshDeviceStatus() {
        thermalText = ThermalLabel.from(ProcessInfo.processInfo.thermalState).rawValue
        let device = UIDevice.current
        if device.batteryLevel < 0 {
            batteryText = device.batteryState == .charging ? "충전 중" : "알 수 없음"
        } else {
            let pct = Int((device.batteryLevel * 100).rounded())
            let plug = (device.batteryState == .charging || device.batteryState == .full) ? "충전" : "배터리"
            batteryText = "\(pct)% · \(plug)"
        }
    }
}
