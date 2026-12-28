// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 감지 필터 시험
//
// 가짜 측정값(밝기·음량)을 실제와 같은 간격으로 필터에 넣고, 어떤 사건이 나오는지 봅니다.
// 카메라·마이크가 없어도 반복할 수 있습니다. 실제 현장 감도는 실기에서 따로 확인해야 합니다.

import XCTest

final class EventFilterEngineTests: XCTestCase {
    /// 허브가 버리지 않는 최소 확신도 (SensorHubModule/types/sensorProtocol.ts 의 minConfidence)
    private let hubMinConfidence = 0.75

    // MARK: - 꼭 잡아야 하는 상황

    func testSuddenBlackoutIsReportedOnceAndAcceptedByHub() {
        for baseline in [20.0, 30, 80, 200] {
            let run = Run { $0.baselineLuma = baseline }
            run.video(hold(baseline, 2) + hold(2, 6))
            XCTAssertEqual(run.codes, [.stageBlackout], "기준 밝기 \(baseline)")
            XCTAssertGreaterThanOrEqual(run.events.first?.confidence ?? 0, hubMinConfidence)
        }
    }

    func testBlackoutThenLightOnRepeats() {
        let run = Run()
        run.video(hold(80, 2) + hold(2, 6) + hold(80, 6) + hold(2, 6) + hold(80, 6))
        XCTAssertEqual(run.codes, [.stageBlackout, .stageLightOn, .stageBlackout, .stageLightOn])
        XCTAssertTrue(run.events.allSatisfy { $0.confidence >= hubMinConfidence })
    }

    func testLightOnWhenAppStartsInDark() {
        let run = Run()
        run.video(hold(2, 3) + hold(80, 3))
        XCTAssertEqual(run.codes, [.stageLightOn])
    }

    func testBlackoutAndSilenceTogetherIsEmergency() {
        for (lightDelay, silenceSetting) in [(0.0, 2.5), (1.5, 2.5), (-1.5, 2.5), (0.0, 5.0)] {
            let run = Run { $0.songEndSilenceSeconds = silenceSetting }
            run.both(
                video: hold(80, 10 + lightDelay) + hold(2, 10 - lightDelay),
                audio: level(-20, 10) + level(-50, 10)
            )
            XCTAssertEqual(run.count(.emergencyBlackoutSilence), 1, "조명 차이 \(lightDelay)초, 침묵 \(silenceSetting)초")
        }
    }

    func testBlackoutAndSilenceIsWarningForEveryone() {
        XCTAssertEqual(EventCode.emergencyBlackoutSilence.severity, .warning)
        XCTAssertEqual(EventCode.emergencyBlackoutSilence.targets, [.all])
    }

    func testBlackoutLongBeforeSilenceIsNotEmergency() {
        let run = Run()
        run.both(video: hold(80, 10) + hold(2, 20), audio: level(-20, 20) + level(-50, 10))
        XCTAssertEqual(run.count(.emergencyBlackoutSilence), 0)
        XCTAssertEqual(run.count(.stageBlackout), 1)
        XCTAssertEqual(run.count(.songEndSilence), 1)
    }

    func testShortBangIsSuddenNoiseAndNotSongEnd() {
        for seconds in [0.1, 0.2, 0.3] {
            let run = Run()
            run.audio(level(-50, 3) + level(-5, seconds) + level(-50, 6))
            XCTAssertEqual(run.codes, [.suddenNoise], "\(seconds)초 폭음")
            XCTAssertGreaterThanOrEqual(run.events.first?.confidence ?? 0, hubMinConfidence)
        }
    }

    func testBangWithReverbAndBangOverMusic() {
        let reverb = Run()
        reverb.audio(level(-50, 3) + [-5] + (1...20).map { -5 - Double($0) * 2.2 } + level(-50, 4))
        XCTAssertEqual(reverb.codes, [.suddenNoise])

        let overMusic = Run()
        overMusic.audio(music(8, around: -25, spread: 2) + level(-5, 0.1) + music(8, around: -25, spread: 2))
        XCTAssertEqual(overMusic.codes, [.suddenNoise])
    }

    func testSongEndAfterRealSong() {
        let run = Run()
        run.audio(music(30, around: -20, spread: 5) + level(-50, 6))
        XCTAssertEqual(run.codes, [.songEndSilence])
        XCTAssertGreaterThanOrEqual(run.events.first?.confidence ?? 0, hubMinConfidence)
    }

    // MARK: - 깜빡임·중복 방지

    func testShortDipDoesNotReport() {
        let run = Run()
        for _ in 0..<5 { run.video(hold(80, 2) + hold(2, 0.375)) }
        run.video(hold(80, 2))
        XCTAssertEqual(run.codes, [])
    }

    func testCooldownLimitsRepeatedBlackouts() {
        let run = Run { $0.cooldownSeconds = 5 }
        for _ in 0..<10 { run.video(hold(80, 1) + hold(2, 1)) }
        XCTAssertGreaterThan(run.count(.stageBlackout), 0)
        XCTAssertLessThanOrEqual(run.count(.stageBlackout), 4, "20초 동안 5초에 한 번을 넘으면 안 됩니다")
        run.assertCooldown(5)
    }

    func testRepeatedBangsReportOnlyFirst() {
        let run = Run()
        run.audio(level(-50, 3))
        for _ in 0..<20 { run.audio(level(-5, 0.1) + level(-40, 0.9)) }
        XCTAssertEqual(run.count(.suddenNoise), 1, "반복되는 북소리는 처음 한 번만")
    }

    func testPauseAndRecalibrateDoNotCreateFalseBlackout() {
        let paused = Run()
        paused.video(hold(80, 2))
        paused.engine.setPaused(true)
        paused.engine.setPaused(false)
        paused.video(hold(2, 4))
        XCTAssertEqual(paused.codes, [])

        let recalibrated = Run()
        recalibrated.video(hold(80, 2))
        _ = recalibrated.engine.recalibrateBaseline(currentLuma: 2, currentNoiseDb: -45)
        recalibrated.video(hold(2, 4))
        XCTAssertEqual(recalibrated.codes, [])
    }

    // MARK: - 정상 상황 오감지

    /// 정상 공연에서 밝기·음량 사건이 새로 생기지 않는지 봅니다.
    func testNormalSituationsStayQuiet() {
        for (name, codes) in normalSituations() {
            print("정상 상황 | \(name) | \(codes.map(\.rawValue))")
            XCTAssertEqual(codes, [], name)
        }
    }

    // MARK: - 수치 비교

    /// 설정과 변화 속도를 바꿔 가며 감지율을 잽니다. 결과는 시험 기록에 남습니다.
    func testDetectionRateAcrossSettings() {
        var blackout = Rate(), light = Rate(), noise = Rate()
        for baseline in [80.0, 120, 200] {
            for debounce in [0.5, 0.7, 1.0] {
                for sensitivity in [0.0, 0.55, 1.0] {
                    for fade in [0.0, 0.25, 0.5, 1, 2, 3, 5, 8] {
                        let run = Run {
                            $0.baselineLuma = baseline
                            $0.debounceSeconds = debounce
                            $0.blackoutSensitivity = sensitivity
                            $0.lightOnSensitivity = sensitivity
                        }
                        run.video(hold(baseline, 2) + ramp(baseline, 2, fade) + hold(2, 5) + hold(baseline, 5))
                        blackout.add(run.count(.stageBlackout) == 1)
                        light.add(run.count(.stageLightOn) == 1)
                    }
                }
            }
        }
        for sensitivity in [0.0, 0.5, 1.0] {
            for peak in [-12.0, -5, 0] {
                for seconds in [0.1, 0.2, 0.3] {
                    let run = Run { $0.suddenNoiseSensitivity = sensitivity }
                    run.audio(level(-50, 3) + level(peak, seconds) + level(-50, 5))
                    noise.add(run.count(.suddenNoise) == 1)
                }
            }
        }
        print("감지율 | 암전 \(blackout) | 조명 켜짐 \(light) | 폭음 \(noise)")
        XCTAssertEqual(blackout.hit, blackout.total)
        XCTAssertEqual(light.hit, light.total)
        XCTAssertEqual(noise.hit, noise.total)
    }

    // MARK: - 도우미

    private func normalSituations() -> [(String, [EventCode])] {
        var random = SeededRandom()
        func video(_ lumas: [Double]) -> [EventCode] {
            let run = Run()
            run.video(lumas)
            return run.codes
        }
        func audio(_ levels: [Double]) -> [EventCode] {
            let run = Run()
            run.audio(levels)
            return run.codes
        }
        let speech = (0..<60).flatMap { _ -> [Double] in
            let words = (0..<Int.random(in: 5...20, using: &random)).map { _ in Double.random(in: -42 ... -26, using: &random) }
            return words + level(-48, Double.random(in: 0.3...2.0, using: &random))
        }
        return [
            ("밝기 흔들림 60초", video((0..<480).map { _ in 80 + Double.random(in: -6...6, using: &random) })),
            ("장면 전환 80→45→80", video(hold(80, 5) + hold(45, 10) + hold(80, 5))),
            ("60초에 걸친 느린 어두워짐", video(hold(80, 3) + ramp(80, 2, 60) + hold(2, 5))),
            ("깜빡이는 조명 10초", video((0..<80).map { $0 % 2 == 0 ? 80 : 2 })),
            ("음악 갑자기 시작해 60초 연주", audio(level(-50, 5) + music(60, around: -20, spread: 5))),
            ("말과 쉼 반복", audio(speech)),
            ("연주 중 1.5초 쉼", audio(music(20, around: -20, spread: 5) + level(-50, 1.5) + music(20, around: -20, spread: 5))),
            ("큰 소리로 시작해 유지", audio(level(-50, 3) + level(-5, 10))),
            ("조용한 객석 60초", audio(music(60, around: -48, spread: 3))),
        ]
    }

    private func hold(_ luma: Double, _ seconds: Double) -> [Double] {
        Array(repeating: luma, count: Int((seconds * 8).rounded()))
    }

    private func ramp(_ from: Double, _ to: Double, _ seconds: Double) -> [Double] {
        let count = Int(seconds * 8)
        guard count > 0 else { return [] }
        return (1...count).map { from + (to - from) * Double($0) / Double(count) }
    }

    private func level(_ db: Double, _ seconds: Double) -> [Double] {
        Array(repeating: db, count: Int((seconds * 10).rounded()))
    }

    private func music(_ seconds: Double, around db: Double, spread: Double) -> [Double] {
        var random = SeededRandom()
        return (0..<Int(seconds * 10)).map { _ in db + Double.random(in: -spread...spread, using: &random) }
    }
}

private struct Rate: CustomStringConvertible {
    var hit = 0
    var total = 0
    mutating func add(_ ok: Bool) {
        total += 1
        if ok { hit += 1 }
    }
    var description: String { "\(hit)/\(total)" }
}

/// 항상 같은 순서의 난수를 내서 시험 결과가 매번 같게 합니다.
private struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64 = 20_261_228
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 31)
    }
}

/// 필터 하나를 켜고 측정값을 시간 순서대로 넣는 도구입니다. 카메라는 초당 8장, 소리는 0.1초 간격입니다.
private final class Run {
    let engine = EventFilterEngine()
    private(set) var events: [FilteredEvent] = []
    private var times: [(EventCode, TimeInterval)] = []
    private let settings: SensorSettings
    private var clock: TimeInterval = 1_000
    private var lastLuma: Double?
    private var lastDb: Double?

    init(_ change: (inout SensorSettings) -> Void = { _ in }) {
        var settings = SensorSettings.default
        change(&settings)
        self.settings = settings.sanitized()
        engine.apply(settings: settings)
        engine.onEvent = { [weak self] event in
            guard let self else { return }
            self.events.append(event)
            self.times.append((event.code, self.clock))
        }
    }

    var codes: [EventCode] { events.map(\.code) }
    func count(_ code: EventCode) -> Int { codes.filter { $0 == code }.count }

    func video(_ lumas: [Double]) {
        for luma in lumas {
            clock += 1.0 / 8
            feed(luma: luma)
        }
    }

    func audio(_ levels: [Double]) {
        for db in levels {
            clock += 0.1
            feed(db: db)
        }
    }

    /// 화면과 소리를 같은 시계로 섞어 넣습니다.
    func both(video: [Double], audio: [Double]) {
        let start = clock
        let steps = video.enumerated().map { (Double($0.offset + 1) / 8, true, $0.element) }
            + audio.enumerated().map { (Double($0.offset + 1) * 0.1, false, $0.element) }
        for (offset, isVideo, value) in steps.sorted(by: { $0.0 < $1.0 }) {
            clock = start + offset
            if isVideo { feed(luma: value) } else { feed(db: value) }
        }
    }

    func assertCooldown(_ seconds: Double, file: StaticString = #filePath, line: UInt = #line) {
        for (code, group) in Dictionary(grouping: times, by: { $0.0 }) {
            for (a, b) in zip(group, group.dropFirst()) {
                XCTAssertGreaterThanOrEqual(b.1 - a.1, seconds, "\(code) 간격", file: file, line: line)
            }
        }
    }

    private func feed(luma: Double) {
        engine.ingestVision(VisionMetrics(timestamp: clock, luma: luma, previousLuma: lastLuma ?? luma, roiMads: [], fps: 8))
        lastLuma = luma
    }

    private func feed(db: Double) {
        let loudLine = settings.baselineNoiseDb + 12.0 - settings.silenceSensitivity * 4.0
        engine.ingestAudio(AudioMetrics(
            timestamp: clock, rmsDb: db, previousRmsDb: lastDb ?? db,
            peakFreqHz: 1_000, peakExcessDb: 0,
            brightDb: db - 15, brightRatio: 0.03, noisiness: 0.3, isSongLoud: db >= loudLine
        ))
        lastDb = db
    }
}
