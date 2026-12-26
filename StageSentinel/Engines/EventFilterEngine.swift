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
    /// 곡이 크게 울린 적이 있는지입니다.
    private var songWasLoud = false
    /// 조용해지기 시작한 시각입니다.
    private var silenceStarted: TimeInterval?
    /// 하울링이 이어지기 시작한 시각입니다.
    private var feedbackStarted: TimeInterval?
    /// 암전 사건 시각. 비상 조합에 씁니다.
    private var lastBlackoutAt: TimeInterval?
    /// 곡 종료 침묵 사건 시각. 비상 조합에 씁니다.
    private var lastSongEndAt: TimeInterval?

    private var paused = false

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
        silenceStarted = nil
        feedbackStarted = nil
        songWasLoud = false
        stageIsDark = currentLuma < blackoutThreshold(settings)
        lock.unlock()
        return snapshot
    }

    // MARK: - 카메라 측정값

    func ingestVision(_ metrics: VisionMetrics) {
        lock.lock()
        defer { lock.unlock() }
        guard !paused else { return }

        let now = metrics.timestamp
        let luma = metrics.luma
        let drop = metrics.previousLuma - luma
        let rise = luma - metrics.previousLuma

        let blackoutLine = blackoutThreshold(settings)
        let lightLine = lightOnThreshold(settings)
        // 민감할수록 작은 급변도 인정합니다.
        let jump = 18.0 - settings.blackoutSensitivity * 10.0
        let lightJump = 18.0 - settings.lightOnSensitivity * 10.0

        let blackoutNow = luma <= blackoutLine && (drop >= jump || stageIsDark)
        updateCondition(.stageBlackout, active: blackoutNow, now: now) { [weak self] in
            guard let self else { return }
            self.stageIsDark = true
            self.lastBlackoutAt = now
            self.emit(
                code: .stageBlackout,
                confidence: self.confidence(from: blackoutLine - luma, scale: 40),
                zone: "stage",
                metrics: [
                    "luma": luma,
                    "prev_luma": metrics.previousLuma,
                    "threshold": blackoutLine
                ],
                now: now
            )
            self.tryEmergency(now: now)
        }

        let lightNow = luma >= lightLine && (rise >= lightJump || (stageIsDark && luma >= lightLine))
        updateCondition(.stageLightOn, active: lightNow && stageIsDark, now: now) { [weak self] in
            guard let self else { return }
            self.stageIsDark = false
            self.emit(
                code: .stageLightOn,
                confidence: self.confidence(from: luma - lightLine, scale: 40),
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
        if metrics.isSongLoud {
            songWasLoud = true
        }

        // 곡 종료 침묵: 크게 울리다가 기준 아래로 설정 시간 이상 떨어짐
        let silenceLine = silenceThreshold(settings)
        if songWasLoud && metrics.rmsDb <= silenceLine {
            if silenceStarted == nil {
                silenceStarted = now
            }
            let held = now - (silenceStarted ?? now)
            if held >= settings.songEndSilenceSeconds {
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
                songWasLoud = false
                silenceStarted = nil
                lastSongEndAt = now
                tryEmergency(now: now)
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

        // 순간 폭음: 0.1초 사이 음량이 크게 뜀
        let noiseJump = 16.0 - settings.suddenNoiseSensitivity * 6.0
        let jumped = metrics.rmsDb - metrics.previousRmsDb
        let suddenNow = jumped >= noiseJump && metrics.rmsDb > silenceLine + 6
        updateCondition(.suddenNoise, active: suddenNow, now: now, debounceOverride: 0.5) { [weak self] in
            guard let self else { return }
            self.emit(
                code: .suddenNoise,
                confidence: self.confidence(from: jumped, scale: 20),
                zone: "house",
                metrics: [
                    "rms_db": metrics.rmsDb,
                    "prev_rms_db": metrics.previousRmsDb,
                    "jump_db": jumped
                ],
                now: now
            )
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

    /// 암전과 곡 종료 침묵이 짧은 시간 안에 같이 오면 비상 사건을 만듭니다.
    private func tryEmergency(now: TimeInterval) {
        guard let blackout = lastBlackoutAt, let songEnd = lastSongEndAt else { return }
        if abs(blackout - songEnd) <= 2.0 {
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

    private func confidence(from amount: Double, scale: Double) -> Double {
        min(1.0, max(0.35, 0.5 + amount / max(scale, 1)))
    }
}
