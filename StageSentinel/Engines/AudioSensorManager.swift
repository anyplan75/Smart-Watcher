// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 마이크로 0.1초마다 소리를 받아 크기(RMS dB)와 주파수 스펙트럼만 계산합니다.
// 외부 AI 라이브러리는 쓰지 않고, 애플 Accelerate(vDSP)만 사용합니다.

import Accelerate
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
    private var previousBandEnergy: [Float] = []
    private var songLoud = false

    /// FFT 크기. 2의 거듭제곱이어야 합니다.
    private let fftSize = 4096
    private let log2n: vDSP_Length = 12
    private var fftSetup: FFTSetup?
    private var window: [Float] = []
    private var realBuffer: [Float] = []
    private var imagBuffer: [Float] = []
    private var magnitudes: [Float] = []

    /// 넓은 대역을 볼 때 나누는 칸 수입니다.
    private let bandCount = 16

    init() {
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        realBuffer = [Float](repeating: 0, count: fftSize / 2)
        imagBuffer = [Float](repeating: 0, count: fftSize / 2)
        magnitudes = [Float](repeating: 0, count: fftSize / 2)
        collected.reserveCapacity(fftSize)
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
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

        let rmsDb = computeRmsDb(slice)
        let spectrum = computeSpectrum(slice)
        let peak = peakInfo(spectrum)
        let rise = broadbandRiseDb(spectrum)

        // 곡이 크게 울리는 상태: 배경 소음보다 충분히 큰 소리
        let loudLine = settings.baselineNoiseDb + 12.0 - (settings.silenceSensitivity * 4.0)
        if rmsDb >= loudLine {
            songLoud = true
        }

        let metrics = AudioMetrics(
            timestamp: CACurrentMediaTime(),
            rmsDb: rmsDb,
            previousRmsDb: previousRmsDb,
            peakFreqHz: peak.freq,
            peakExcessDb: peak.excessDb,
            broadbandRiseDb: rise,
            isSongLoud: songLoud
        )
        previousRmsDb = rmsDb
        previousBandEnergy = bandEnergies(spectrum)

        DispatchQueue.main.async { [weak self] in
            self?.lastRmsDb = rmsDb
        }
        onMetrics?(metrics)
    }

    /// vDSP로 실효값(RMS)을 구한 뒤 데시벨로 바꿉니다.
    private func computeRmsDb(_ samples: [Float]) -> Double {
        var rms: Float = 0
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(samples.count))
        }
        let safe = max(Double(rms), 1.0e-8)
        return 20.0 * log10(safe)
    }

    /// 해닝 창을 씌운 뒤 실수 FFT 크기를 구합니다.
    private func computeSpectrum(_ samples: [Float]) -> [Float] {
        var padded = [Float](repeating: 0, count: fftSize)
        let copyCount = min(samples.count, fftSize)
        for i in 0..<copyCount {
            padded[i] = samples[i]
        }

        var windowed = [Float](repeating: 0, count: fftSize)
        vDSP_vmul(padded, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))

        guard let fftSetup else { return magnitudes }

        realBuffer.withUnsafeMutableBufferPointer { realPtr in
            imagBuffer.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    let complex = raw.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(complex.baseAddress!, 2, &split, 1, vDSP_Length(fftSize / 2))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(fftSize / 2))
            }
        }
        return magnitudes
    }

    /// 가장 큰 봉우리와, 주변 평균보다 얼마나 솟았는지(dB)를 구합니다.
    private func peakInfo(_ spectrum: [Float]) -> (freq: Double, excessDb: Double) {
        let n = spectrum.count
        guard n > 8 else { return (0, 0) }

        var peakIndex = 1
        var peakValue: Float = 0
        // 아주 낮은 바람 소리는 건너뜁니다.
        for i in 4..<(n - 1) {
            if spectrum[i] > peakValue {
                peakValue = spectrum[i]
                peakIndex = i
            }
        }

        let neighborRadius = 12
        var sum: Float = 0
        var count: Float = 0
        let start = max(1, peakIndex - neighborRadius)
        let end = min(n - 1, peakIndex + neighborRadius)
        for i in start...end {
            if abs(i - peakIndex) <= 1 { continue }
            sum += spectrum[i]
            count += 1
        }
        let neighbor = max(sum / max(count, 1), 1.0e-12)
        let peak = max(peakValue, 1.0e-12)
        let excessDb = 10.0 * log10(Double(peak / neighbor))
        let freq = Double(peakIndex) * sampleRate / Double(fftSize)
        return (freq, excessDb)
    }

    /// 넓은 주파수 칸 에너지가 직전 0.1초보다 얼마나 올랐는지 봅니다.
    private func broadbandRiseDb(_ spectrum: [Float]) -> Double {
        let bands = bandEnergies(spectrum)
        guard previousBandEnergy.count == bands.count, !bands.isEmpty else { return 0 }
        var risen = 0
        var totalRise: Float = 0
        for i in 0..<bands.count {
            let prev = max(previousBandEnergy[i], 1.0e-12)
            let now = max(bands[i], 1.0e-12)
            let db = 10.0 * log10(now / prev)
            if db > 3 {
                risen += 1
            }
            totalRise += db
        }
        // 칸의 절반 이상이 같이 커져야 박수처럼 넓은 소리로 봅니다.
        if risen < bandCount / 2 {
            return 0
        }
        return Double(totalRise / Float(bands.count))
    }

    private func bandEnergies(_ spectrum: [Float]) -> [Float] {
        let n = spectrum.count
        guard n > bandCount else { return [Float](repeating: 0, count: bandCount) }
        var bands = [Float](repeating: 0, count: bandCount)
        let width = max(1, n / bandCount)
        for b in 0..<bandCount {
            let start = b * width
            let end = min(n, start + width)
            var sum: Float = 0
            if start < end {
                spectrum.withUnsafeBufferPointer { ptr in
                    vDSP_sve(ptr.baseAddress!.advanced(by: start), 1, &sum, vDSP_Length(end - start))
                }
            }
            bands[b] = sum
        }
        return bands
    }

    /// 곡 종료 판정 뒤, 다음 곡을 기다리도록 큰 소리 깃발을 내립니다.
    func markSongEnded() {
        analysisQueue.async { [weak self] in
            self?.songLoud = false
        }
    }
}
