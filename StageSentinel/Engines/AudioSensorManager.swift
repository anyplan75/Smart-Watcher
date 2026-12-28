// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 마이크 소리를 0.1초씩 모아 AudioAnalyzer 에 넘기고, 나온 숫자를 필터에 전달합니다.

import AVFoundation
import Combine
import Foundation
import QuartzCore

/// 마이크 귀 역할. 음량과 스펙트럼으로 공연 소리 사건을 가늠할 재료를 만듭니다.
final class AudioSensorManager: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var permissionDenied = false
    @Published private(set) var statusText = "마이크 대기"
    @Published private(set) var lastRmsDb: Double = -80

    var onMetrics: ((AudioMetrics) -> Void)?

    private let engine = AVAudioEngine()
    private let analysisQueue = DispatchQueue(label: "StageSentinel.audio.analysis")
    private var settings = SensorSettings.default
    private var analyzing = false
    private var sampleRate: Double = 48_000
    private var collected: [Float] = []
    private var previousRmsDb: Double = -80

    private let analyzer = AudioAnalyzer()

    deinit {
        stop()
    }

    func apply(settings: SensorSettings) {
        analysisQueue.async { [weak self] in
            self?.settings = settings.sanitized()
        }
    }

    func prepare() {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted:
            configureSession()
        case .undetermined:
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                if granted {
                    self?.configureSession()
                } else {
                    DispatchQueue.main.async {
                        self?.permissionDenied = true
                        self?.statusText = "마이크 권한이 없습니다"
                    }
                }
            }
        default:
            DispatchQueue.main.async { [weak self] in
                self?.permissionDenied = true
                self?.statusText = "설정에서 마이크 권한을 허용해 주세요"
            }
        }
    }

    func start() {
        configureSession()
        analysisQueue.async { [weak self] in
            self?.analyzing = true
        }
        do {
            let input = engine.inputNode
            let format = input.inputFormat(forBus: 0)
            sampleRate = format.sampleRate > 0 ? format.sampleRate : 48_000
            input.removeTap(onBus: 0)
            // 0.1초 분량. 시스템이 조금 다르게 줄 수 있어 받아서 다시 모읍니다.
            let frames = AVAudioFrameCount(max(256, sampleRate * 0.1))
            input.installTap(onBus: 0, bufferSize: frames, format: format) { [weak self] buffer, _ in
                self?.consume(buffer: buffer)
            }
            engine.prepare()
            try engine.start()
            DispatchQueue.main.async { [weak self] in
                self?.isRunning = true
                self?.statusText = "마이크 동작 중"
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.isRunning = false
                self?.statusText = "마이크를 열 수 없습니다"
            }
        }
    }

    func stop() {
        analysisQueue.async { [weak self] in
            self?.analyzing = false
        }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }
        DispatchQueue.main.async { [weak self] in
            self?.isRunning = false
            self?.statusText = "마이크 정지"
        }
    }

    func setAnalyzing(_ enabled: Bool) {
        analysisQueue.async { [weak self] in
            self?.analyzing = enabled
        }
    }

    /// 녹음 전용, 측정 모드. 자동 이득·잡음 처리를 최소화합니다.
    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true, options: [])
            // iOS 공개 API에는 AGC를 직접 끄는 스위치가 없습니다.
            // .measurement 모드는 시스템이 소리 크기를 덜 만지게 합니다.
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.statusText = "오디오 세션을 열지 못했습니다"
            }
        }
    }

    private func consume(buffer: AVAudioPCMBuffer) {
        guard analyzing else { return }
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }

        var chunk = [Float](repeating: 0, count: count)
        chunk.withUnsafeMutableBufferPointer { dest in
            dest.baseAddress!.update(from: channel, count: count)
        }

        analysisQueue.async { [weak self] in
            self?.appendAndAnalyze(chunk)
        }
    }

    /// 0.1초가 모이면 RMS와 FFT를 계산합니다.
    private func appendAndAnalyze(_ chunk: [Float]) {
        collected.append(contentsOf: chunk)
        let needed = Int(sampleRate * 0.1)
        guard collected.count >= needed else { return }

        let slice = Array(collected.prefix(needed))
        collected.removeFirst(needed)

        let metrics = analyzer.analyze(
            slice,
            sampleRate: sampleRate,
            settings: settings,
            timestamp: CACurrentMediaTime(),
            previousRmsDb: previousRmsDb
        )
        previousRmsDb = metrics.rmsDb

        DispatchQueue.main.async { [weak self] in
            self?.lastRmsDb = metrics.rmsDb
        }
        onMetrics?(metrics)
    }
}
