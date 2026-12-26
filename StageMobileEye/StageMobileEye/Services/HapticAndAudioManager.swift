//
//  HapticAndAudioManager.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  경보를 몸으로 느끼게 하는 진동과, 이어폰으로만 들려주는 음성 안내를 맡습니다.
//  - WARNING: 짧은 진동 2회
//  - CRITICAL: 강한 연속 진동 3회
//  - 음성 안내(한국어)는 블루투스·유선 이어폰이 연결됐을 때만 읽습니다.
//    이어폰이 없으면 소리 없이 진동과 화면만 씁니다. 공연 중 스피커로 소리가 새지 않게 하려는 것입니다.
//

import AVFoundation
import CoreHaptics
import UIKit

@MainActor
final class HapticAndAudioManager: NSObject, ObservableObject {
    /// 이어폰(블루투스·유선)이 연결돼 있으면 true
    @Published private(set) var earphoneConnected = false

    private var engine: CHHapticEngine?
    private let supportsHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private let synthesizer = AVSpeechSynthesizer()
    private let fallbackImpact = UIImpactFeedbackGenerator(style: .heavy)
    private let fallbackNotify = UINotificationFeedbackGenerator()

    /// 이어폰으로 보는 출력 종류. 스피커·수화기·차량·에어플레이는 넣지 않습니다.
    private static let earphonePorts: Set<AVAudioSession.Port> = [
        .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE,
    ]

    override init() {
        super.init()
        synthesizer.delegate = self
        prepareEngine()
        refreshRoute()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(routeChanged),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    // MARK: - 경보·결과 알림

    /// 경보 한 건을 진동과(이어폰이면) 음성으로 알립니다.
    func announce(alert: MobileAlertPayload) {
        switch alert.severity {
        case .critical: playCritical()
        case .warning: playWarning()
        case .info: break
        }
        speak(alert.tts_briefing, interrupt: alert.severity == .critical)
    }

    /// 스팟 체크 결과를 알립니다. 이상 발견이면 짧은 진동 2회를 줍니다.
    func announce(spotResult: SpotCheckResPayload) {
        if spotResult.status == .issueFound {
            playWarning()
        } else {
            fallbackNotify.notificationOccurred(.success)
        }
        speak(spotResult.tts_briefing, interrupt: true)
    }

    // MARK: - 진동

    /// 짧은 진동 2회
    func playWarning() {
        let events = [0.0, 0.18].map { time in
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.8),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.6),
                ],
                relativeTime: time
            )
        }
        play(events: events, fallbackCount: 2)
    }

    /// 강한 연속 진동 3회
    func playCritical() {
        let events = [0.0, 0.55, 1.1].map { time in
            CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.9),
                ],
                relativeTime: time,
                duration: 0.4
            )
        }
        play(events: events, fallbackCount: 3)
    }

    private func prepareEngine() {
        guard supportsHaptics else { return }
        do {
            let newEngine = try CHHapticEngine()
            newEngine.playsHapticsOnly = true
            // 시스템이 엔진을 멈추면 다음 진동 때 다시 켭니다.
            newEngine.resetHandler = { [weak newEngine] in
                try? newEngine?.start()
            }
            engine = newEngine
        } catch {
            engine = nil
        }
    }

    private func play(events: [CHHapticEvent], fallbackCount: Int) {
        guard supportsHaptics, let engine else {
            playFallback(count: fallbackCount)
            return
        }
        do {
            try engine.start()
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            playFallback(count: fallbackCount)
        }
    }

    /// 진동 엔진을 못 쓰는 기기에서 쓰는 대체 진동입니다.
    private func playFallback(count: Int) {
        for i in 0..<count {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.3) { [fallbackImpact] in
                fallbackImpact.impactOccurred(intensity: 1.0)
            }
        }
    }

    // MARK: - 음성 안내

    /// 이어폰이 연결돼 있을 때만 한국어로 읽습니다. 아니면 아무 소리도 내지 않습니다.
    func speak(_ text: String, interrupt: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        } catch {
            return
        }
        refreshRoute()
        guard earphoneConnected else { return }

        if synthesizer.isSpeaking {
            guard interrupt else { return }
            synthesizer.stopSpeaking(at: .immediate)
        }
        try? audio.setActive(true)
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: "ko-KR")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    private func refreshRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        earphoneConnected = outputs.contains { Self.earphonePorts.contains($0.portType) }
    }

    @objc private func routeChanged(_ note: Notification) {
        Task { @MainActor in
            self.refreshRoute()
            // 이어폰을 빼면 읽던 안내를 곧바로 멈춥니다. 스피커로 새지 않게 합니다.
            if !self.earphoneConnected && self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
        }
    }

    /// 다 읽고 나면 오디오 세션을 내려 다른 앱 소리를 되돌리고 전력을 아낍니다.
    private func releaseAudioSession() {
        guard !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

extension HapticAndAudioManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioSession() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioSession() }
    }
}
