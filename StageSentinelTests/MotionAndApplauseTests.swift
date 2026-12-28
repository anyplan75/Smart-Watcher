// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 움직임·박수 시험
//
// 움직임은 구역별 변화량(MAD)을 초당 8장 간격으로 넣습니다.
// 박수는 코드로 만든 소리를 실제 분석기(AudioAnalyzer)에 통과시킨 뒤 필터에 넣습니다.
// 실제 카메라·마이크와 현장 울림은 실기에서 따로 확인해야 합니다.

import XCTest

final class MotionTests: XCTestCase {
    /// 허브가 버리지 않는 최소 확신도 (SensorHubModule/types/sensorProtocol.ts 의 minConfidence)
    private let hubMinConfidence = 0.75

    func testEnterAndExitRateAcrossSettings() {
        var enter = Tally(), exit = Tally()
        for sensitivity in [0.0, 0.5, 1.0] {
            for debounce in [0.5, 0.7, 1.0] {
                for strength in [1.05, 1.3, 2, 4] {
                    let line = 18 - sensitivity * 12
                    let run = MotionRun { $0.motionSensitivity = sensitivity; $0.debounceSeconds = debounce }
                    run.feed([still(2) + move(3, line * strength) + still(4)])
                    let accepted = run.events.filter { $0.confidence >= hubMinConfidence }.map(\.code)
                    enter.add(accepted.filter { $0 == .motionEnter }.count == 1)
                    exit.add(accepted.filter { $0 == .motionExit }.count == 1)
                }
            }
        }
        print("감지율 | 움직임 시작 \(enter) | 움직임 사라짐 \(exit)")
        XCTAssertEqual(enter.hit, enter.total)
        XCTAssertEqual(exit.hit, exit.total)
    }

    func testSeparateShortMotionsNeverAddUp() {
        var quiet = Tally()
        for length in [0.125, 0.25, 0.375] {
            for gap in [0.375, 0.5, 1, 2, 5] {
                let run = MotionRun()
                for _ in 0..<5 { run.feed([move(length, 40) + still(gap)]) }
                quiet.add(run.events.isEmpty)
            }
        }
        print("오감지 없음 | 떨어진 짧은 움직임 \(quiet)")
        XCTAssertEqual(quiet.hit, quiet.total)
    }

    func testShortMotionsInDifferentZonesNeverAddUp() {
        let run = MotionRun()
        run.feed([
            still(1) + move(0.375, 40) + still(3),
            still(1.375) + move(0.375, 40) + still(2.625),
            still(1.75) + move(0.375, 40) + still(2.25)
        ])
        XCTAssertEqual(run.labels, [])
    }

    func testOneWeakFrameDoesNotBreakRealMotion() {
        let run = MotionRun()
        run.feed([still(1) + (move(0.25, 40) + still(0.125)) * 6 + still(3)])
        XCTAssertEqual(run.labels, ["MOTION_ENTER roi_1", "MOTION_EXIT roi_1"])
    }

    func testBusyZoneDoesNotHideExitOfAnotherZone() {
        let run = MotionRun()
        run.feed([move(20, 40), still(6) + move(3, 40) + still(11)])
        XCTAssertEqual(run.labels, ["MOTION_ENTER roi_1", "MOTION_ENTER roi_2", "MOTION_EXIT roi_2"])
    }

    /// 같은 사건은 쿨다운 동안 다시 나가지 않지만, 움직임이 이어지면 둘째 구역도 뒤이어 알립니다.
    func testTwoZonesAtOnceAreBothReportedAfterCooldown() {
        let run = MotionRun()
        run.feed([still(1) + move(8, 40) + still(8), still(1) + move(8, 40) + still(8)])
        XCTAssertEqual(Set(run.labels), [
            "MOTION_ENTER roi_1", "MOTION_ENTER roi_2", "MOTION_EXIT roi_1", "MOTION_EXIT roi_2"
        ])
        XCTAssertEqual(run.labels.count, 4)
        run.assertCooldown(4)
    }

    /// "들어옴"을 알리지 않은 구역이 "사라짐"만 알리면 받는 사람이 헷갈립니다.
    func testExitNeverComesWithoutEnter() {
        var random = Dice()
        for _ in 0..<50 {
            let run = MotionRun()
            for _ in 0..<30 {
                run.feed((0..<3).map { _ in
                    Double.random(in: 0...1, using: &random) < 0.4 ? move(1, 40) : still(1)
                })
            }
            for zone in 1...3 {
                let codes = run.events.filter { $0.zone == "roi_\(zone)" }.map(\.code)
                for (index, code) in codes.enumerated() {
                    XCTAssertEqual(code, index % 2 == 0 ? .motionEnter : .motionExit)
                }
            }
            run.assertCooldown(4)
        }
    }

    func testNormalSituationsStayQuiet() {
        var random = Dice()
        let noise = (0..<4_800).map { _ in Double.random(in: 0...8, using: &random) }
        let cuts = (still(1.875) + move(0.125, 60)) * 60
        let shortStop = move(3, 40) + (still(0.5) + move(1, 40)) * 10
        for (name, mads, expected) in [
            ("카메라 잡음 10분", noise, [String]()),
            ("2초마다 조명이 순간 바뀜 2분", cuts, []),
            ("배우가 0.5초씩 멈칫", shortStop, ["MOTION_ENTER roi_1"])
        ] {
            let run = MotionRun()
            run.feed([mads])
            print("정상 상황 | \(name) | \(run.labels)")
            XCTAssertEqual(run.labels, expected, name)
        }
    }

    func testPauseForgetsOldMotion() {
        let run = MotionRun()
        run.feed([move(2, 40)])
        run.engine.setPaused(true)
        run.engine.setPaused(false)
        run.feed([still(5)])
        XCTAssertEqual(run.labels, ["MOTION_ENTER roi_1"])
    }

    private func still(_ seconds: Double) -> [Double] { move(seconds, 1) }
    private func move(_ seconds: Double, _ mad: Double) -> [Double] {
        Array(repeating: mad, count: Int((seconds * 8).rounded()))
    }
}

final class ApplauseTests: XCTestCase {
    private let hubMinConfidence = 0.75

    func testApplauseRateAcrossSettings() {
        var fromQuiet = Tally(), afterSong = Tally()
        // 소리를 만드는 데 시간이 걸려 크기별로 한 번만 만듭니다.
        let songEnding = Sound.music(5, -20) + Sound.fade(Sound.music(1.5, -20))
        let sounds = [-35.0, -25, -15].map { level -> (quiet: [Float], song: [Float]) in
            let applause = Sound.applause(6, level)
            return (Sound.room(3) + applause + Sound.room(1), songEnding + applause)
        }
        for sensitivity in [0.0, 0.5, 1.0] {
            for debounce in [0.5, 0.7, 1.0] {
                for sound in sounds {
                    let change: (inout SensorSettings) -> Void = {
                        $0.applauseSensitivity = sensitivity
                        $0.debounceSeconds = debounce
                    }
                    let quiet = SoundRun(change)
                    quiet.play(sound.quiet)
                    fromQuiet.add(quiet.accepted(hubMinConfidence) == 1)

                    let song = SoundRun(change)
                    song.play(sound.song)
                    afterSong.add(song.accepted(hubMinConfidence) == 1)
                }
            }
        }
        print("감지율 | 조용하다가 박수 \(fromQuiet) | 곡이 끝나고 박수 \(afterSong)")
        XCTAssertEqual(fromQuiet.hit, fromQuiet.total)
        XCTAssertEqual(afterSong.hit, afterSong.total)
    }

    func testLongApplauseIsReportedOnceAndNextApplauseAgain() {
        let run = SoundRun()
        run.play(Sound.room(3) + Sound.applause(20, -20))
        XCTAssertEqual(run.count, 1)
        run.play(Sound.room(6) + Sound.applause(6, -20))
        XCTAssertEqual(run.count, 2)
    }

    func testNormalSoundsAreNotApplause() {
        for (name, sound) in [
            ("조용한 객석", Sound.room(20)),
            ("음악이 갑자기 시작", Sound.room(3) + Sound.music(15, -15)),
            ("말소리와 쉼", Sound.room(2) + Sound.speech(15, -28)),
            ("0.2초 폭음", Sound.room(3) + Sound.applause(0.2, -5) + Sound.room(3)),
            ("손뼉 한두 번씩", Sound.room(3) + (Sound.applause(0.1, -15) + Sound.room(0.9)) * 8),
            ("하울링", Sound.room(3) + Sound.tone(3, 2_500, -15))
        ] {
            let run = SoundRun { $0.applauseSensitivity = 1 }
            run.play(sound)
            print("정상 상황 | \(name) | 박수 \(run.count)")
            XCTAssertEqual(run.count, 0, name)
        }
    }
}

// MARK: - 도우미

private struct Tally: CustomStringConvertible {
    var hit = 0
    var total = 0
    mutating func add(_ ok: Bool) {
        total += 1
        if ok { hit += 1 }
    }
    var description: String { "\(hit)/\(total)" }
}

private struct Dice: RandomNumberGenerator {
    private var state: UInt64 = 20_261_228
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 31)
    }
}

private func * <T>(items: [T], times: Int) -> [T] {
    (0..<times).flatMap { _ in items }
}

private final class MotionRun {
    let engine = EventFilterEngine()
    private(set) var events: [FilteredEvent] = []
    private var times: [(EventCode, TimeInterval)] = []
    private var clock: TimeInterval = 1_000

    init(_ change: (inout SensorSettings) -> Void = { _ in }) {
        var settings = SensorSettings.default
        change(&settings)
        engine.apply(settings: settings)
        engine.onEvent = { [weak self] event in
            guard let self else { return }
            self.events.append(event)
            self.times.append((event.code, self.clock))
        }
    }

    var labels: [String] { events.map { "\($0.code.rawValue) \($0.zone)" } }

    /// 구역마다 같은 길이의 변화량 목록을 넣습니다.
    func feed(_ zones: [[Double]]) {
        for frame in 0..<(zones.map(\.count).min() ?? 0) {
            clock += 1.0 / 8
            engine.ingestVision(VisionMetrics(
                timestamp: clock, luma: 80, previousLuma: 80, roiMads: zones.map { $0[frame] }, fps: 8
            ))
        }
    }

    func assertCooldown(_ seconds: Double, file: StaticString = #filePath, line: UInt = #line) {
        for (code, group) in Dictionary(grouping: times, by: { $0.0 }) {
            for (a, b) in zip(group, group.dropFirst()) {
                XCTAssertGreaterThanOrEqual(b.1 - a.1, seconds, "\(code) 간격", file: file, line: line)
            }
        }
    }
}

private final class SoundRun {
    private let engine = EventFilterEngine()
    private let analyzer = AudioAnalyzer()
    private let settings: SensorSettings
    private var clock: TimeInterval = 1_000
    private var lastDb = -80.0
    private var applause: [FilteredEvent] = []

    init(_ change: (inout SensorSettings) -> Void = { _ in }) {
        var settings = SensorSettings.default
        change(&settings)
        self.settings = settings.sanitized()
        engine.apply(settings: settings)
        engine.onEvent = { [weak self] event in
            if event.code == .applauseSurge { self?.applause.append(event) }
        }
    }

    var count: Int { applause.count }
    func accepted(_ minimum: Double) -> Int { applause.filter { $0.confidence >= minimum }.count }

    func play(_ samples: [Float]) {
        let size = Int(Sound.rate / 10)
        for start in stride(from: 0, through: samples.count - size, by: size) {
            clock += 0.1
            let metrics = analyzer.analyze(
                Array(samples[start..<(start + size)]),
                sampleRate: Sound.rate, settings: settings, timestamp: clock, previousRmsDb: lastDb
            )
            lastDb = metrics.rmsDb
            engine.ingestAudio(metrics)
        }
    }
}

/// 시험용 소리를 만듭니다. db 는 평균 크기입니다. 모든 소리에 -50dB 의 낮은 객석 소음을 깝니다.
private enum Sound {
    static let rate = 48_000.0

    static func room(_ seconds: Double) -> [Float] {
        withRoom([Float](repeating: 0, count: Int(seconds * rate)))
    }

    /// 40명이 저마다 초당 4번쯤 치는 손뼉. 손뼉 하나는 1~5kHz 가 강한 5ms 안팎의 잡음입니다.
    static func applause(_ seconds: Double, _ db: Double) -> [Float] {
        var dice = Dice()
        var out = [Float](repeating: 0, count: Int(seconds * rate))
        for _ in 0..<max(8, Int(seconds * 160)) {
            let start = Int.random(in: 0..<out.count, using: &dice)
            let volume = Float.random(in: 0.3...1, using: &dice)
            var low: Float = 0, lower: Float = 0
            for i in 0..<min(1_200, out.count - start) {
                let white = Float.random(in: -1...1, using: &dice)
                low += 0.45 * (white - low)
                lower += 0.12 * (low - lower)
                out[start + i] += volume * (low - lower) * exp(-Float(i) / 240)
            }
        }
        return withRoom(scaled(out, db))
    }

    /// 화음(배음 12개)과 0.5초마다 치는 북소리입니다.
    static func music(_ seconds: Double, _ db: Double) -> [Float] {
        let notes = [110.0, 220, 277.2, 329.6, 440]
        let partials = notes.flatMap { note in (1...12).map { (note * Double($0), 1 / pow(Double($0), 1.3)) } }
        var out = tones(seconds, partials)
        for i in out.indices {
            let beat = (Double(i) / rate).truncatingRemainder(dividingBy: 0.5)
            out[i] += Float(6 * exp(-beat * 18) * sin(2 * .pi * 60 * beat))
        }
        return withRoom(scaled(out, db))
    }

    /// 배음 많은 목소리와, 말 사이의 짧은 "스" 소리와 쉼입니다.
    static func speech(_ seconds: Double, _ db: Double) -> [Float] {
        var dice = Dice()
        var out = tones(seconds, (1...25).map { (140 * Double($0), 1 / pow(Double($0), 1.1)) })
        for i in out.indices {
            let beat = (Double(i) / rate).truncatingRemainder(dividingBy: 0.6)
            if beat > 0.45 { out[i] = 0 } else if beat > 0.35 { out[i] = Float.random(in: -0.5...0.5, using: &dice) }
        }
        return withRoom(scaled(out, db))
    }

    static func tone(_ seconds: Double, _ hz: Double, _ db: Double) -> [Float] {
        withRoom(scaled(tones(seconds, [(hz, 1)]), db))
    }

    static func fade(_ samples: [Float]) -> [Float] {
        samples.enumerated().map { $0.element * (1 - Float($0.offset) / Float(samples.count)) }
    }

    private static func tones(_ seconds: Double, _ partials: [(hz: Double, volume: Double)]) -> [Float] {
        var out = [Float](repeating: 0, count: Int(seconds * rate))
        for (hz, volume) in partials {
            // sin 을 매번 부르지 않고 앞의 두 값으로 다음 값을 구해 시험을 빠르게 합니다.
            let step = 2 * Double.pi * hz / rate
            let turn = 2 * cos(step)
            var before = -sin(step) * volume, now = 0.0
            for i in out.indices {
                out[i] += Float(now)
                (before, now) = (now, turn * now - before)
            }
        }
        return out
    }

    private static func scaled(_ samples: [Float], _ db: Double) -> [Float] {
        let power = samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(samples.count, 1))
        let gain = Float(pow(10, db / 20) / max(power.squareRoot(), 1.0e-9))
        return samples.map { $0 * gain }
    }

    private static func withRoom(_ samples: [Float]) -> [Float] {
        var dice = Dice()
        var low: Float = 0
        return samples.map { sample in
            low += 0.05 * (Float.random(in: -1...1, using: &dice) - low)
            return sample + low * 0.034
        }
    }
}
