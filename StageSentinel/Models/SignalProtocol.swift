// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 이 파일은 서버와 주고받는 메시지 모양, 감시 설정값, 화면에서 쓰는 기록 형식을 모아 둡니다.
// 비밀 값(비밀번호, 토큰)은 여기에 넣지 않습니다. 서버 주소는 설정 화면에서만 입력합니다.

import Foundation

// MARK: - 메시지 종류

/// 웹소켓으로 오가는 메시지 종류입니다.
enum SignalType: String, Codable {
    case event = "EVENT"
    case heartbeat = "HEARTBEAT"
    case ack = "ACK"
    case command = "COMMAND"
}

/// 이벤트가 어느 감각에서 왔는지 표시합니다.
enum EventCategory: String, Codable {
    case visual = "VISUAL"
    case audio = "AUDIO"
    case system = "SYSTEM"
}

/// 얼마나 급한 일인지 표시합니다.
enum EventSeverity: String, Codable {
    case info = "INFO"
    case warning = "WARNING"
    case critical = "CRITICAL"
}

/// 이 이벤트를 받아야 할 현장 시스템입니다.
enum EventTarget: String, Codable {
    case audio = "AUDIO"
    case lighting = "LIGHTING"
    case video = "VIDEO"
    case intercom = "INTERCOM"
    case all = "ALL"
}

/// 앱이 서버에 알리는 감시 상태입니다.
enum MonitorStatus: String, Codable {
    case active = "ACTIVE"
    case paused = "PAUSED"
}

/// 서버가 앱에 시키는 동작입니다.
enum CommandAction: String, Codable {
    case pauseDetection = "PAUSE_DETECTION"
    case resumeDetection = "RESUME_DETECTION"
    case recalibrateBaseline = "RECALIBRATE_BASELINE"
}

/// 화면과 하트비트에 보여 줄 기기 온도 상태입니다.
enum ThermalLabel: String {
    case nominal = "NOMINAL"
    case fair = "FAIR"
    case serious = "SERIOUS"
    case critical = "CRITICAL"

    static func from(_ state: ProcessInfo.ThermalState) -> ThermalLabel {
        switch state {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .fair
        }
    }
}

// MARK: - 이벤트 코드

/// 앱이 서버로 보내는 사건 이름입니다.
enum EventCode: String, Codable {
    case stageBlackout = "STAGE_BLACKOUT"
    case stageLightOn = "STAGE_LIGHT_ON"
    case motionEnter = "MOTION_ENTER"
    case motionExit = "MOTION_EXIT"
    case songEndSilence = "SONG_END_SILENCE"
    case applauseSurge = "APPLAUSE_SURGE"
    case feedbackDetected = "FEEDBACK_DETECTED"
    case suddenNoise = "SUDDEN_NOISE"
    case emergencyBlackoutSilence = "EMERGENCY_BLACKOUT_SILENCE"

    var category: EventCategory {
        switch self {
        case .stageBlackout, .stageLightOn, .motionEnter, .motionExit:
            return .visual
        case .songEndSilence, .applauseSurge, .feedbackDetected, .suddenNoise:
            return .audio
        case .emergencyBlackoutSilence:
            return .system
        }
    }

    var severity: EventSeverity {
        switch self {
        // 곡이 끝나며 일부러 암전하는 정상 연출에서도 나오므로 긴급(CRITICAL)이 아닌 주의로 알립니다.
        case .emergencyBlackoutSilence, .stageBlackout, .feedbackDetected, .suddenNoise:
            return .warning
        case .stageLightOn, .motionEnter, .motionExit, .songEndSilence, .applauseSurge:
            return .info
        }
    }

    var targets: [EventTarget] {
        switch self {
        case .stageBlackout, .stageLightOn:
            return [.lighting, .video]
        case .motionEnter, .motionExit:
            return [.video, .lighting]
        case .songEndSilence, .applauseSurge:
            return [.audio, .lighting]
        case .feedbackDetected, .suddenNoise:
            return [.audio]
        case .emergencyBlackoutSilence:
            return [.all]
        }
    }

    /// 초보자가 로그에서 바로 읽을 수 있는 한글 설명입니다.
    var koreanMessage: String {
        switch self {
        case .stageBlackout:
            return "무대가 갑자기 어두워졌습니다."
        case .stageLightOn:
            return "무대 조명이 다시 켜졌습니다."
        case .motionEnter:
            return "감시 구역에 움직임이 들어왔습니다."
        case .motionExit:
            return "감시 구역의 움직임이 사라졌습니다."
        case .songEndSilence:
            return "연주가 끝난 뒤 객석이 조용해졌습니다."
        case .applauseSurge:
            return "박수나 함성처럼 넓은 소리 대역이 갑자기 커졌습니다."
        case .feedbackDetected:
            return "하울링처럼 좁은 주파수 소리가 계속 커지고 있습니다."
        case .suddenNoise:
            return "순간적으로 큰 소리가 났습니다."
        case .emergencyBlackoutSilence:
            return "무대 암전과 공연 종료 침묵이 동시에 발생했습니다."
        }
    }
}

// MARK: - 공통 봉투

/// 모든 메시지가 공유하는 겉봉투입니다. payload 모양은 종류마다 다릅니다.
struct SignalEnvelope<Payload: Codable>: Codable {
    var id: String
    var type: String
    var source: String
    var timestamp: Int64
    var payload: Payload
}

/// 종류만 먼저 읽어서 ACK/COMMAND를 가려낼 때 씁니다.
struct SignalHeader: Codable {
    var id: String
    var type: String
    var source: String
    var timestamp: Int64
}

// MARK: - payload 4종

/// EVENT 메시지 본문입니다. metrics 는 숫자 값만 넣습니다.
struct EventPayload: Codable {
    var category: String
    var code: String
    var severity: String
    var confidence: Double
    var zone: String
    var targets: [String]
    var metrics: [String: Double]
    var message: String
}

/// HEARTBEAT 메시지 본문입니다. 5초마다 보냅니다.
struct HeartbeatPayload: Codable {
    var status: String
    var battery_pct: Int
    var is_charging: Bool
    var thermal_state: String
    var fps: Int
}

/// ACK 메시지 본문입니다. 서버가 이벤트를 받았는지 알려 줍니다.
struct AckPayload: Codable {
    var ref_id: String
    var accepted: Bool
}

/// COMMAND 메시지 본문입니다. 서버가 앱 동작을 바꿉니다.
struct CommandPayload: Codable {
    var action: String
    var params: CommandParams?
}

/// COMMAND 의 추가 값입니다. 예: 일시정지 시간(초).
struct CommandParams: Codable {
    var duration_sec: Double?
}

// MARK: - 감시 구역 (ROI)

/// 화면을 0~1 비율로 나눈 감시 사각형입니다. 최대 3개까지 씁니다.
struct NormalizedRect: Codable, Equatable, Identifiable {
    var id: UUID
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(id: UUID = UUID(), x: Double, y: Double, width: Double, height: Double) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// 너무 작은 사각형은 실수로 그린 것으로 보고 버립니다.
    var isUsable: Bool {
        width >= 0.04 && height >= 0.04
    }

    func clamped() -> NormalizedRect {
        let nx = min(max(x, 0), 1)
        let ny = min(max(y, 0), 1)
        let nw = min(max(width, 0), 1 - nx)
        let nh = min(max(height, 0), 1 - ny)
        return NormalizedRect(id: id, x: nx, y: ny, width: nw, height: nh)
    }
}

// MARK: - 설정값

/// 설정 화면에서 고치는 모든 값입니다. 비밀 값은 없습니다.
struct SensorSettings: Codable, Equatable {
    /// 예: ws://192.168.0.10:8090/sensor
    var serverURL: String
    /// 메시지 source 칸에 들어갑니다.
    var deviceName: String
    /// 0에 가까울수록 둔하고, 1에 가까울수록 민감합니다.
    var blackoutSensitivity: Double
    var lightOnSensitivity: Double
    var motionSensitivity: Double
    var silenceSensitivity: Double
    var applauseSensitivity: Double
    var feedbackSensitivity: Double
    var suddenNoiseSensitivity: Double
    /// 조건이 이 시간(초) 이상 이어져야 사건으로 인정합니다. 0.5~1.0
    var debounceSeconds: Double
    /// 같은 사건을 다시 보내기까지 기다리는 시간(초). 3~5
    var cooldownSeconds: Double
    /// 곡이 끝난 뒤 조용해야 하는 시간(초). 기본 2.5
    var songEndSilenceSeconds: Double
    /// 사용자가 지정한 감시 구역. 최대 3개.
    var rois: [NormalizedRect]
    /// 기준 무대의 평균 밝기(0~255). 재설정 때 갱신됩니다.
    var baselineLuma: Double
    /// 객석 배경 소음(dB). 재설정 때 갱신됩니다.
    var baselineNoiseDb: Double
    /// 노출을 잠갔는지 여부입니다.
    var exposureLocked: Bool

    static let `default` = SensorSettings(
        serverURL: "ws://192.168.0.10:8090/sensor",
        deviceName: "ipad_pro3_stage_cam",
        blackoutSensitivity: 0.55,
        lightOnSensitivity: 0.55,
        motionSensitivity: 0.50,
        silenceSensitivity: 0.50,
        applauseSensitivity: 0.50,
        feedbackSensitivity: 0.50,
        suddenNoiseSensitivity: 0.50,
        debounceSeconds: 0.7,
        cooldownSeconds: 4.0,
        songEndSilenceSeconds: 2.5,
        rois: [],
        baselineLuma: 80,
        baselineNoiseDb: -45,
        exposureLocked: false
    )

    /// 슬라이더 값을 안전한 범위로 자릅니다.
    func sanitized() -> SensorSettings {
        var copy = self
        copy.blackoutSensitivity = copy.blackoutSensitivity.clamped(to: 0...1)
        copy.lightOnSensitivity = copy.lightOnSensitivity.clamped(to: 0...1)
        copy.motionSensitivity = copy.motionSensitivity.clamped(to: 0...1)
        copy.silenceSensitivity = copy.silenceSensitivity.clamped(to: 0...1)
        copy.applauseSensitivity = copy.applauseSensitivity.clamped(to: 0...1)
        copy.feedbackSensitivity = copy.feedbackSensitivity.clamped(to: 0...1)
        copy.suddenNoiseSensitivity = copy.suddenNoiseSensitivity.clamped(to: 0...1)
        copy.debounceSeconds = copy.debounceSeconds.clamped(to: 0.5...1.0)
        copy.cooldownSeconds = copy.cooldownSeconds.clamped(to: 3.0...5.0)
        copy.songEndSilenceSeconds = max(1.0, copy.songEndSilenceSeconds)
        if copy.rois.count > 3 {
            copy.rois = Array(copy.rois.prefix(3))
        }
        copy.rois = copy.rois.map { $0.clamped() }.filter { $0.isUsable }
        if copy.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            copy.deviceName = SensorSettings.default.deviceName
        }
        return copy
    }
}

// MARK: - 센서가 필터에 넘기는 측정값

/// 카메라 한 프레임을 가볍게 요약한 값입니다.
struct VisionMetrics {
    var timestamp: TimeInterval
    var luma: Double
    var previousLuma: Double
    var roiMads: [Double]
    var fps: Int
}

/// 마이크 0.1초 구간을 요약한 값입니다.
struct AudioMetrics {
    var timestamp: TimeInterval
    var rmsDb: Double
    var previousRmsDb: Double
    var peakFreqHz: Double
    var peakExcessDb: Double
    /// 1~8kHz 소리의 크기(dB)와 전체에서 차지하는 비율(0~1)입니다.
    var brightDb: Double
    var brightRatio: Double
    /// 뾰족한 음 없이 고르게 퍼진 정도(0~1). 박수는 0.6 근처입니다.
    var noisiness: Double
    var isSongLoud: Bool
}

/// 필터를 통과해 서버로 보낼 준비가 된 사건입니다.
struct FilteredEvent {
    var code: EventCode
    var confidence: Double
    var zone: String
    var metrics: [String: Double]
    var message: String
}

// MARK: - 화면 기록

/// 최근 전송 기록 한 줄입니다.
struct EventLogItem: Identifiable, Equatable {
    var id: String
    var timeText: String
    var code: String
    var message: String
    var acked: Bool
    var accepted: Bool?
}

// MARK: - 메시지 만들기 / 읽기

enum SignalCodec {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = []
        return encoder
    }()

    private static let decoder = JSONDecoder()

    /// 현재 시각을 밀리초 정수로 바꿉니다.
    static func nowMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    /// 명세 형식의 이벤트 번호를 만듭니다. 예: evt_1766547012345_01
    static func makeEventId(sequence: Int) -> String {
        let millis = nowMillis()
        let seq = String(format: "%02d", sequence % 100)
        return "evt_\(millis)_\(seq)"
    }

    static func encodeEvent(id: String, source: String, payload: EventPayload) -> String? {
        let envelope = SignalEnvelope(
            id: id,
            type: SignalType.event.rawValue,
            source: source,
            timestamp: nowMillis(),
            payload: payload
        )
        return encode(envelope)
    }

    static func encodeHeartbeat(id: String, source: String, payload: HeartbeatPayload) -> String? {
        let envelope = SignalEnvelope(
            id: id,
            type: SignalType.heartbeat.rawValue,
            source: source,
            timestamp: nowMillis(),
            payload: payload
        )
        return encode(envelope)
    }

    static func decodeHeader(_ text: String) -> SignalHeader? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? decoder.decode(SignalHeader.self, from: data)
    }

    static func decodeAck(_ text: String) -> SignalEnvelope<AckPayload>? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? decoder.decode(SignalEnvelope<AckPayload>.self, from: data)
    }

    static func decodeCommand(_ text: String) -> SignalEnvelope<CommandPayload>? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? decoder.decode(SignalEnvelope<CommandPayload>.self, from: data)
    }

    private static func encode<T: Codable>(_ value: T) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - 설정 저장

/// 설정값을 기기 안에만 저장합니다. 서버 주소는 비밀 키가 아니므로 평문으로 둡니다.
enum SettingsStore {
    private static let key = "StageSentinel.settings.v1"

    static func load() -> SensorSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(SensorSettings.self, from: data) else {
            return .default
        }
        return decoded.sanitized()
    }

    static func save(_ settings: SensorSettings) {
        let clean = settings.sanitized()
        if let data = try? JSONEncoder().encode(clean) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
