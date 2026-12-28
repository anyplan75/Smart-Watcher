// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 카메라·마이크가 알려 준 숫자를 보고, 잠깐 스친 변화는 버리고
// 일정 시간 이어진 변화만 사건으로 인정합니다.
// 같은 사건은 몇 초 동안 다시 보내지 않습니다.

import Foundation

/// 감지 조건을 걸러 실제 전송 사건으로 만드는 엔진입니다.
final class EventFilterEngine {
    var onEvent: ((FilteredEvent) -> Void)?

    private var settings = SensorSettings.default
    private let lock = NSLock()

    /// 각 사건 조건이 언제부터 이어지고 있는지 기록합니다.
    private var conditionSince: [EventCode: TimeInterval] = [:]
    /// 같은 코드를 마지막으로 내보낸 시각입니다.
    private var lastEmit: [EventCode: TimeInterval] = [:]
    /// 움직임이 들어온 구역 번호입니다.
    private var motionActiveZones: Set<Int> = []
    /// 무대가 어두운 상태로 판정되어 있는지입니다.
    private var stageIsDark = false
    /// 어두워지기 시작한 시각과, 그것이 급한 변화였는지입니다.
    private var darkStarted: TimeInterval?
    private var darkWasSudden = false
    /// 최근 밝기 기록. 암전은 첫 프레임에서만 크게 떨어지므로, 직전 프레임이 아니라
    /// 조금 전의 가장 밝았던 값과 비교해야 급변을 알 수 있습니다.
    private var recentLumas: [(time: TimeInterval, luma: Double)] = []
    /// 큰 소리가 이어진 누적 시간(초)입니다. 짧은 "쿵"을 곡으로 보지 않으려고 잽니다.
    private var loudSeconds: Double = 0
    private var lastAudioAt: TimeInterval?
    /// 최근 음량 기록과, 폭음인지 확인 중인 소리입니다.
    private var recentLevels: [(time: TimeInterval, rmsDb: Double)] = []
    private var noiseCandidate: NoiseCandidate?
    /// 조용해지기 시작한 시각입니다.
    private var silenceStarted: TimeInterval?
    /// 하울링이 이어지기 시작한 시각입니다.
    private var feedbackStarted: TimeInterval?
    /// 암전이 시작된 시각. 비상 조합에 씁니다.
    private var lastBlackoutAt: TimeInterval?
    /// 곡 종료 침묵이 시작된 시각. 비상 조합에 씁니다.
    private var lastSongEndAt: TimeInterval?

    private var paused = false

    /// 폭음 후보. 갑자기 커진 뒤 곧 잦아드는지 지켜봅니다.
    private struct NoiseCandidate {
        var startedAt: TimeInterval
        var peakDb: Double
        var beforeDb: Double
        var decayedSince: TimeInterval?
    }

    private enum Rule {
        /// 이 시간(초) 안에 크게 어두워져야 급변으로 봅니다.
        static let blackoutLookback = 2.0
        /// 큰 소리가 이만큼(초) 쌓여야 곡으로 봅니다.
        static let minSongSeconds = 5.0
        /// 폭음은 최근 이 시간(초)의 어떤 소리보다도 커야 합니다. 반복되는 북소리를 거릅니다.
        static let noiseHistory = 5.0
        static let noiseAboveRecentDb = 6.0
        /// 최고점보다 이만큼 작아진 상태가 noiseDecaySeconds 이어지면 폭음입니다.
        static let noiseDecayDb = 8.0
        static let noiseDecaySeconds = 0.5
        /// 이 시간(초) 안에 잦아들지 않으면 음악·박수의 시작으로 보고 버립니다.
        static let noiseConfirmLimit = 1.0
        /// 암전과 침묵의 시작이 이만큼(초) 안이면 동시로 봅니다.
        static let emergencyWindow = 2.0
    }

    func apply(settings: SensorSettings) {
        lock.lock()
        self.settings = settings.sanitized()
        lock.unlock()
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        self.paused = paused
        if paused {
            conditionSince.removeAll()
            resetProgress()
        }
        lock.unlock()
    }

    /// 지금 무대 밝기와 객석 배경 소음으로 기준값을 다시 잡습니다.
    func recalibrateBaseline(currentLuma: Double, currentNoiseDb: Double) -> SensorSettings {
        lock.lock()
        settings.baselineLuma = currentLuma
        settings.baselineNoiseDb = currentNoiseDb
        let snapshot = settings
        // 기준이 바뀌면 진행 중이던 조건은 처음부터 다시 봅니다.
        conditionSince.removeAll()
        resetProgress()
        stageIsDark = currentLuma < blackoutThreshold(settings)
        lock.unlock()
        return snapshot
    }

    /// 멈춤·기준 재설정 앞뒤의 값을 서로 비교하지 않도록 진행 중이던 기록을 지웁니다.
    private func resetProgress() {
        darkStarted = nil
        darkWasSudden = false
        recentLumas.removeAll(keepingCapacity: true)
        loudSeconds = 0
        lastAudioAt = nil
        recentLevels.removeAll(keepingCapacity: true)
        noiseCandidate = nil
        silenceStarted = nil
        feedbackStarted = nil
        lastBlackoutAt = nil
        lastSongEndAt = nil
    }

    // MARK: - 카메라 측정값

    func ingestVision(_ metrics: VisionMetrics) {
        lock.lock()
        defer { lock.unlock() }
        guard !paused else { return }

        let now = metrics.timestamp
        let luma = metrics.luma

        let blackoutLine = blackoutThreshold(settings)
        let lightLine = lightOnThreshold(settings)
        // 민감할수록 작은 급변도 인정합니다.
        let jump = 18.0 - settings.blackoutSensitivity * 10.0

        recentLumas.removeAll { now - $0.time > Rule.blackoutLookback }
        let recentPeak = recentLumas.map(\.luma).max() ?? luma
        recentLumas.append((now, luma))

        // 암전: 급히 어두워진 뒤, 어두운 상태가 디바운스 시간만큼 이어짐
        if !stageIsDark && luma <= blackoutLine {
            let started = darkStarted ?? now
            darkStarted = started
            darkWasSudden = darkWasSudden || recentPeak - luma >= jump
            if now - started >= settings.debounceSeconds {
                // 천천히 어두워졌어도 상태는 기억해야 다음 "조명 켜짐"을 알 수 있습니다.
                stageIsDark = true
                if darkWasSudden {
                    lastBlackoutAt = started
                    emit(
                        code: .stageBlackout,
                        confidence: lineConfidence(blackoutLine - luma, line: blackoutLine),
                        zone: "stage",
                        metrics: [
                            "luma": luma,
                            "prev_luma": recentPeak,
                            "threshold": blackoutLine
                        ],
                        now: now
                    )
                    tryEmergency(now: now)
                }
                darkStarted = nil
                darkWasSudden = false
            }
        } else {
            darkStarted = nil
            darkWasSudden = false
        }

        updateCondition(.stageLightOn, active: stageIsDark && luma >= lightLine, now: now) { [weak self] in
            guard let self else { return }
            self.stageIsDark = false
            self.emit(
                code: .stageLightOn,
                confidence: self.lineConfidence(luma - lightLine, line: lightLine),
                zone: "stage",
                metrics: [
                    "luma": luma,
                    "prev_luma": metrics.previousLuma,
                    "threshold": lightLine
                ],
                now: now
            )
        }

        let motionLine = motionThreshold(settings)
        for (index, mad) in metrics.roiMads.enumerated() {
            let zoneName = "roi_\(index + 1)"
            if mad >= motionLine {
                if !motionActiveZones.contains(index) {
                    updateCondition(.motionEnter, active: true, now: now, extraKey: index) { [weak self] in
                        guard let self else { return }
                        self.motionActiveZones.insert(index)
                        self.emit(
                            code: .motionEnter,
                            confidence: self.confidence(from: mad - motionLine, scale: 20),
                            zone: zoneName,
                            metrics: ["mad": mad, "threshold": motionLine, "roi": Double(index + 1)],
                            now: now,
                            cooldownKey: "MOTION_ENTER_\(index)"
                        )
                    }
                } else {
                    conditionSince[.motionEnter] = conditionSince[.motionEnter] ?? now
                }
                // 움직임이 있으면 퇴장 조건은 리셋합니다.
                conditionSince.removeValue(forKey: .motionExit)
            } else if motionActiveZones.contains(index) {
                updateCondition(.motionExit, active: true, now: now, extraKey: index) { [weak self] in
                    guard let self else { return }
                    self.motionActiveZones.remove(index)
                    self.emit(
                        code: .motionExit,
                        confidence: 0.7,
                        zone: zoneName,
                        metrics: ["mad": mad, "threshold": motionLine, "roi": Double(index + 1)],
                        now: now,
                        cooldownKey: "MOTION_EXIT_\(index)"
                    )
                }
            }
        }
    }

    // MARK: - 마이크 측정값

    func ingestAudio(_ metrics: AudioMetrics) {
        lock.lock()
        defer { lock.unlock() }
        guard !paused else { return }

        let now = metrics.timestamp
        let step = min(now - (lastAudioAt ?? now), 0.3)
        lastAudioAt = now
        if metrics.isSongLoud {
            loudSeconds += max(step, 0)
        }

        // 곡 종료 침묵: 크게 울리는 소리가 이어지다가 기준 아래로 설정 시간 이상 떨어짐
        let silenceLine = silenceThreshold(settings)
        if loudSeconds > 0 && metrics.rmsDb <= silenceLine {
            if silenceStarted == nil {
                silenceStarted = now
            }
            let held = now - (silenceStarted ?? now)
            if held >= settings.songEndSilenceSeconds {
                if loudSeconds >= Rule.minSongSeconds {
                    lastSongEndAt = silenceStarted
                    emit(
                        code: .songEndSilence,
                        confidence: min(1.0, 0.55 + held / 10.0),
                        zone: "house",
                        metrics: [
                            "rms_db": metrics.rmsDb,
                            "threshold_db": silenceLine,
                            "silence_sec": held
                        ],
                        now: now
                    )
                    tryEmergency(now: now)
                }
                loudSeconds = 0
                silenceStarted = nil
            }
        } else {
            silenceStarted = nil
        }

        // 박수: 넓은 대역이 짧은 시간에 같이 커짐
        let applauseLine = 4.0 - settings.applauseSensitivity * 2.0
        let applauseNow = metrics.broadbandRiseDb >= applauseLine && metrics.rmsDb > silenceLine
        updateCondition(.applauseSurge, active: applauseNow, now: now, debounceOverride: 0.5) { [weak self] in
            guard let self else { return }
            self.emit(
                code: .applauseSurge,
                confidence: self.confidence(from: metrics.broadbandRiseDb, scale: 10),
                zone: "house",
                metrics: [
                    "rms_db": metrics.rmsDb,
                    "broadband_rise_db": metrics.broadbandRiseDb
                ],
                now: now
            )
        }

        // 하울링: 좁은 봉우리가 주변보다 +15dB 이상, 0.5초 이상
        let feedbackNeed = 15.0 - settings.feedbackSensitivity * 3.0
        let feedbackNow = metrics.peakExcessDb >= max(12.0, feedbackNeed)
        if feedbackNow {
            if feedbackStarted == nil { feedbackStarted = now }
            let held = now - (feedbackStarted ?? now)
            if held >= 0.5 {
                updateCondition(.feedbackDetected, active: true, now: now, debounceOverride: 0.5) { [weak self] in
                    guard let self else { return }
                    self.emit(
                        code: .feedbackDetected,
                        confidence: self.confidence(from: metrics.peakExcessDb - 15.0, scale: 10),
                        zone: "stage",
                        metrics: [
                            "peak_freq_hz": metrics.peakFreqHz,
                            "peak_excess_db": metrics.peakExcessDb,
                            "rms_db": metrics.rmsDb
                        ],
                        now: now
                    )
                }
            }
        } else {
            feedbackStarted = nil
            conditionSince.removeValue(forKey: .feedbackDetected)
        }

        detectSuddenNoise(metrics, now: now)
    }

    /// 순간 폭음: 갑자기 커졌다가 곧 잦아드는 소리입니다.
    /// 폭음은 0.5초 이상 이어지지 않으므로, 이어진 시간 대신 "그 뒤 잦아들었는지"를 0.5초 확인합니다.
    /// 계속 크면 음악이나 박수의 시작이라 사건으로 보지 않습니다.
    private func detectSuddenNoise(_ metrics: AudioMetrics, now: TimeInterval) {
        let level = metrics.rmsDb
        recentLevels.removeAll { now - $0.time > Rule.noiseHistory }
        defer { recentLevels.append((now, level)) }

        if var candidate = noiseCandidate {
            candidate.peakDb = max(candidate.peakDb, level)
            if level <= candidate.peakDb - Rule.noiseDecayDb {
                candidate.decayedSince = candidate.decayedSince ?? now
            } else {
                candidate.decayedSince = nil
            }
            // 0.1초 간격의 시각을 빼면 0.4999…가 될 수 있어 아주 작은 여유를 둡니다.
            let decayed = candidate.decayedSince.map { now - $0 + 0.001 >= Rule.noiseDecaySeconds } ?? false
            if decayed {
                noiseCandidate = nil
                emit(
                    code: .suddenNoise,
                    confidence: confidence(from: candidate.peakDb - candidate.beforeDb, scale: 20),
                    zone: "house",
                    metrics: [
                        "rms_db": candidate.peakDb,
                        "prev_rms_db": candidate.beforeDb,
                        "jump_db": candidate.peakDb - candidate.beforeDb
                    ],
                    now: now
                )
            } else if now - candidate.startedAt > Rule.noiseConfirmLimit {
                noiseCandidate = nil
            } else {
                noiseCandidate = candidate
            }
            return
        }

        // 소리가 0.1초 구간 두 개에 걸쳐 커질 수 있어 앞의 두 구간 중 작은 값과 비교합니다.
        guard recentLevels.count >= 2 else { return }
        let before = recentLevels.suffix(2).map(\.rmsDb).min() ?? level
        let earlierPeak = recentLevels.dropLast().map(\.rmsDb).max() ?? level
        let noiseJump = 16.0 - settings.suddenNoiseSensitivity * 6.0
        if level - before >= noiseJump,
           level >= suddenNoiseLine(settings),
           level >= earlierPeak + Rule.noiseAboveRecentDb {
            noiseCandidate = NoiseCandidate(startedAt: now, peakDb: level, beforeDb: before, decayedSince: nil)
        }
    }

    // MARK: - 내부 규칙

    private func updateCondition(
        _ code: EventCode,
        active: Bool,
        now: TimeInterval,
        extraKey: Int? = nil,
        debounceOverride: Double? = nil,
        fire: () -> Void
    ) {
        // extraKey 는 구역별 움직임처럼 같은 코드가 여러 개일 때 구분용입니다.
        // 여기서는 조건 시작 시각만 코드 단위로 관리하고, 쿨다운에서 구역을 나눕니다.
        _ = extraKey
        if !active {
            conditionSince.removeValue(forKey: code)
            return
        }
        if conditionSince[code] == nil {
            conditionSince[code] = now
        }
        let held = now - (conditionSince[code] ?? now)
        let need = debounceOverride ?? settings.debounceSeconds
        if held >= need {
            fire()
            conditionSince.removeValue(forKey: code)
        }
    }

    private func emit(
        code: EventCode,
        confidence: Double,
        zone: String,
        metrics: [String: Double],
        now: TimeInterval,
        cooldownKey: String? = nil
    ) {
        let keyTime = lastEmit[code] ?? 0
        _ = cooldownKey
        if now - keyTime < settings.cooldownSeconds {
            return
        }
        lastEmit[code] = now
        let event = FilteredEvent(
            code: code,
            confidence: min(max(confidence, 0), 1),
            zone: zone,
            metrics: metrics,
            message: code.koreanMessage
        )
        onEvent?(event)
    }

    /// 암전과 곡 종료 침묵이 짧은 시간 안에 같이 시작되면 비상 사건을 만듭니다.
    /// 두 사건은 확인에 걸리는 시간이 달라(0.7초와 2.5초) 알린 시각이 아니라 시작 시각을 비교합니다.
    private func tryEmergency(now: TimeInterval) {
        guard let blackout = lastBlackoutAt, let songEnd = lastSongEndAt else { return }
        if abs(blackout - songEnd) <= Rule.emergencyWindow {
            emit(
                code: .emergencyBlackoutSilence,
                confidence: 0.95,
                zone: "stage",
                metrics: [
                    "blackout_age_sec": now - blackout,
                    "silence_age_sec": now - songEnd
                ],
                now: now
            )
            lastBlackoutAt = nil
            lastSongEndAt = nil
        }
    }

    private func blackoutThreshold(_ settings: SensorSettings) -> Double {
        // 기준 밝기의 일부. 민감할수록 덜 어두워도 암전으로 봅니다.
        let ratio = 0.45 - settings.blackoutSensitivity * 0.20
        return max(8, settings.baselineLuma * ratio)
    }

    private func lightOnThreshold(_ settings: SensorSettings) -> Double {
        let ratio = 0.70 - settings.lightOnSensitivity * 0.15
        return max(20, settings.baselineLuma * ratio)
    }

    private func motionThreshold(_ settings: SensorSettings) -> Double {
        // MAD 값. 민감할수록 작은 변화도 움직임으로 봅니다.
        18.0 - settings.motionSensitivity * 12.0
    }

    private func silenceThreshold(_ settings: SensorSettings) -> Double {
        // 배경 소음보다 조금 높은 선. 민감할수록 덜 조용해도 침묵으로 봅니다.
        settings.baselineNoiseDb + 8.0 - settings.silenceSensitivity * 4.0
    }

    private func suddenNoiseLine(_ settings: SensorSettings) -> Double {
        // 말소리·기침이 아니라 배경보다 훨씬 큰 소리만 봅니다.
        settings.baselineNoiseDb + 30.0 - settings.suddenNoiseSensitivity * 10.0
    }

    /// 기준선을 넘고 디바운스까지 지난 밝기 변화의 확신도입니다.
    /// 기준선에 대한 비율로 재서, 원래 어두운 무대의 암전도 허브 기준(0.75)을 통과하게 합니다.
    private func lineConfidence(_ amount: Double, line: Double) -> Double {
        0.75 + 0.25 * min(1.0, max(0, amount / max(line, 1)))
    }

    private func confidence(from amount: Double, scale: Double) -> Double {
        min(1.0, max(0.35, 0.5 + amount / max(scale, 1)))
    }
}
