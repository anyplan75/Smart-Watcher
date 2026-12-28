// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 0.1초 분량의 소리에서 크기(RMS dB)와 주파수 특징만 계산합니다.
// 마이크와 떼어 놓아서 녹음 파일로도 같은 계산을 시험할 수 있습니다.
// 외부 AI 라이브러리는 쓰지 않고, 애플 Accelerate(vDSP)만 사용합니다.

import Accelerate
import Foundation

final class AudioAnalyzer {
    /// FFT 크기. 2의 거듭제곱이어야 합니다.
    private let fftSize = 4096
    private let log2n: vDSP_Length = 12
    private let fftSetup: FFTSetup?
    private var window: [Float]
    private var realBuffer: [Float]
    private var imagBuffer: [Float]
    private var magnitudes: [Float]

    init() {
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        window = [Float](repeating: 0, count: fftSize)
        realBuffer = [Float](repeating: 0, count: fftSize / 2)
        imagBuffer = [Float](repeating: 0, count: fftSize / 2)
        magnitudes = [Float](repeating: 0, count: fftSize / 2)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    func analyze(
        _ samples: [Float],
        sampleRate: Double,
        settings: SensorSettings,
        timestamp: TimeInterval,
        previousRmsDb: Double
    ) -> AudioMetrics {
        let rmsDb = computeRmsDb(samples)
        let spectrum = computeSpectrum(samples)
        let peak = peakInfo(spectrum, sampleRate: sampleRate)
        let bright = brightInfo(spectrum, sampleRate: sampleRate)
        // 지금 이 0.1초가 배경 소음보다 충분히 큰지. 얼마나 이어졌는지는 필터가 셉니다.
        let loudLine = settings.baselineNoiseDb + 12.0 - (settings.silenceSensitivity * 4.0)
        return AudioMetrics(
            timestamp: timestamp,
            rmsDb: rmsDb,
            previousRmsDb: previousRmsDb,
            peakFreqHz: peak.freq,
            peakExcessDb: peak.excessDb,
            brightDb: rmsDb + 10.0 * log10(max(bright.ratio, 1.0e-6)),
            brightRatio: bright.ratio,
            noisiness: bright.noisiness,
            isSongLoud: rmsDb >= loudLine
        )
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
    private func peakInfo(_ spectrum: [Float], sampleRate: Double) -> (freq: Double, excessDb: Double) {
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

    /// 박수를 알아보는 두 가지 특징입니다. 둘 다 0~1 입니다.
    /// - ratio: 전체 소리 중 1~8kHz 가 차지하는 비율. 박수는 높고, 음악과 말소리는 저음이 많아 낮습니다.
    /// - noisiness: 1~6kHz 를 좁은 칸으로 나눠 본 고른 정도. 박수는 0.6 근처이고, 음높이가 있는 소리는 낮습니다.
    private func brightInfo(_ spectrum: [Float], sampleRate: Double) -> (ratio: Double, noisiness: Double) {
        let n = spectrum.count
        let hzPerBin = sampleRate / Double(fftSize)
        func bin(_ hz: Double) -> Int { min(n, Int((hz / hzPerBin).rounded(.up))) }

        let total = sum(spectrum, 4, n)
        guard total > 1.0e-12 else { return (0, 0) }
        let ratio = Double(sum(spectrum, bin(1_000), bin(8_000)) / total)

        // 칸마다 "고르다면 나올 에너지"를 더해 실제 에너지와 비교합니다.
        // 큰 칸이 더 크게 반영되므로 하울링처럼 한 음만 큰 소리는 0에 가까워집니다.
        let width = 16
        var evenEnergy = 0.0
        var energy = 0.0
        var start = bin(1_000)
        while start + width <= bin(6_000) {
            var logSum = 0.0
            for i in start..<(start + width) {
                logSum += log(Double(max(spectrum[i], 1.0e-20)))
            }
            evenEnergy += exp(logSum / Double(width)) * Double(width)
            energy += Double(sum(spectrum, start, start + width))
            start += width
        }
        return (min(1, ratio), energy > 0 ? min(1, evenEnergy / energy) : 0)
    }

    private func sum(_ values: [Float], _ start: Int, _ end: Int) -> Float {
        guard start < end else { return 0 }
        var result: Float = 0
        values.withUnsafeBufferPointer { ptr in
            vDSP_sve(ptr.baseAddress!.advanced(by: start), 1, &result, vDSP_Length(end - start))
        }
        return result
    }
}
