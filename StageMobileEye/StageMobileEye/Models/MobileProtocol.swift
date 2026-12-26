//
//  MobileProtocol.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  허브(SensorHubModule)의 /mobile 채널과 주고받는 JSON 모양입니다.
//  필드 이름은 SensorHubModule/types/extendedProtocol.ts 와 글자 하나까지 같아야 합니다.
//  이 앱은 알림 확인과 수동 스팟 체크만 합니다. 음향·조명·영상 장비를 제어하지 않습니다.
//

import Foundation

/// 허브가 보내는 메시지의 보낸 이 이름입니다.
let hubSourceName = "central_controller"

/// 질의를 말하지 않고 탭만 했을 때 쓰는 기본 질의입니다. 허브의 DEFAULT_SPOT_QUERY 와 같습니다.
let defaultSpotQuery = "현재 상태와 이상 여부 확인"

/// 스팟 체크 위치 태그입니다. 허브 LocationHint 와 같은 글자를 씁니다.
let spotLocationTags = ["무대 좌측", "앰프랙", "조명 트러스", "객석"]

// MARK: - 메시지 종류

/// /mobile 에서 오가는 메시지 종류 (extendedProtocol.ts MobileSignalType)
enum MobileSignalType: String, Codable {
    case mobileAlert = "MOBILE_ALERT"
    case spotCheckReq = "SPOT_CHECK_REQ"
    case spotCheckRes = "SPOT_CHECK_RES"
}

// MARK: - 겉봉투

/// 모든 메시지의 겉봉투 { id, type, source, timestamp, payload }
struct MobileEnvelope<Payload: Codable>: Codable {
    let id: String
    let type: String
    let source: String
    /// 밀리초 단위 시각
    let timestamp: Int64
    let payload: Payload
}

/// 종류만 먼저 알아보려고 겉봉투 앞부분만 읽을 때 씁니다.
struct MobileEnvelopeHeader: Decodable {
    let id: String
    let type: String
    let source: String
    let timestamp: Int64
}

// MARK: - MOBILE_ALERT (허브 → iPhone)

/// 경보 심각도. 모르는 글자가 오면 INFO 로 봅니다.
enum AlertSeverity: String, Codable, Comparable {
    case info = "INFO"
    case warning = "WARNING"
    case critical = "CRITICAL"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AlertSeverity(rawValue: raw.uppercased()) ?? .info
    }

    private var rank: Int {
        switch self {
        case .info: return 0
        case .warning: return 1
        case .critical: return 2
        }
    }

    static func < (lhs: AlertSeverity, rhs: AlertSeverity) -> Bool {
        lhs.rank < rhs.rank
    }

    /// 화면에 보이는 한국어 이름
    var label: String {
        switch self {
        case .info: return "안내"
        case .warning: return "주의"
        case .critical: return "긴급"
        }
    }
}

/// 경보 카드에 붙는 공연 문맥 (extendedProtocol.ts MobileAlertContext)
struct MobileAlertContext: Codable, Hashable {
    let cue_number: String
    let lighting_state: String
    let audio_state: String
    let camera_zone: String

    init(cue_number: String, lighting_state: String, audio_state: String, camera_zone: String) {
        self.cue_number = cue_number
        self.lighting_state = lighting_state
        self.audio_state = audio_state
        self.camera_zone = camera_zone
    }

    /// 칸이 비어 와도 앱이 멈추지 않게 빈 글자로 채웁니다.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cue_number = try c.decodeIfPresent(String.self, forKey: .cue_number) ?? "-"
        lighting_state = try c.decodeIfPresent(String.self, forKey: .lighting_state) ?? ""
        audio_state = try c.decodeIfPresent(String.self, forKey: .audio_state) ?? ""
        camera_zone = try c.decodeIfPresent(String.self, forKey: .camera_zone) ?? ""
    }
}

/// MOBILE_ALERT 본문 (extendedProtocol.ts MobileAlertPayload)
struct MobileAlertPayload: Codable, Hashable {
    let ref_event_id: String
    let severity: AlertSeverity
    /// 목록에 보이는 20자 이내 요약
    let summary: String
    /// 이어폰으로 읽어 줄 10초 이내 음성 안내
    let tts_briefing: String
    let context: MobileAlertContext
    /// 사진 주소. 사진이 없으면 nil. "/snapshots/{id}.jpg" 처럼 경로만 올 수 있습니다.
    let snapshot_url: String?
}

// MARK: - SPOT_CHECK (iPhone ↔ 허브)

/// SPOT_CHECK_REQ 본문 (extendedProtocol.ts SpotCheckReqPayload)
struct SpotCheckReqPayload: Codable {
    let location_hint: String
    let query_text: String
    /// 가로 800px, 품질 70% JPEG 를 Base64 로 바꾼 값
    let image_base64: String
}

/// 스팟 체크 결과 상태 (extendedProtocol.ts SpotCheckStatus). 모르는 글자는 UNCLEAR 로 봅니다.
enum SpotCheckStatus: String, Codable {
    case normal = "NORMAL"
    case issueFound = "ISSUE_FOUND"
    case unclear = "UNCLEAR"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SpotCheckStatus(rawValue: raw.uppercased()) ?? .unclear
    }

    var label: String {
        switch self {
        case .normal: return "이상 없음"
        case .issueFound: return "이상 발견"
        case .unclear: return "판단 어려움"
        }
    }
}

/// SPOT_CHECK_RES 본문 (extendedProtocol.ts SpotCheckResPayload)
struct SpotCheckResPayload: Codable, Hashable {
    /// 요청 겉봉투의 id
    let ref_id: String
    let status: SpotCheckStatus
    /// 20자 이내 요약
    let summary: String
    /// 1~2문장 음성 안내
    let tts_briefing: String
}

// MARK: - 화면용 기록

/// 받은 경보 한 건. 받은 시각을 함께 기억합니다.
struct ReceivedAlert: Identifiable, Hashable {
    let id: String
    let payload: MobileAlertPayload
    let receivedAt: Date
    /// 받을 때 연결돼 있던 허브 주소. 사진 경로를 이 주소에 붙입니다.
    let hubURL: URL?

    /// 사진 내려받기 주소. 경로만 오면 허브 주소(ws→http, wss→https)에 붙입니다.
    var snapshotURL: URL? {
        guard let raw = payload.snapshot_url, !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return URL(string: raw)
        }
        guard let hubURL, var parts = URLComponents(url: hubURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        parts.scheme = hubURL.scheme == "wss" ? "https" : "http"
        parts.path = raw.hasPrefix("/") ? raw : "/" + raw
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}

// MARK: - 메시지 만들기·읽기

enum MobileProtocolCodec {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()
    private static let decoder = JSONDecoder()

    /// 밀리초 단위 현재 시각
    static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// SPOT_CHECK_REQ 글자를 만듭니다.
    static func encodeSpotCheck(id: String, source: String, payload: SpotCheckReqPayload) -> String? {
        let envelope = MobileEnvelope(
            id: id,
            type: MobileSignalType.spotCheckReq.rawValue,
            source: source,
            timestamp: nowMillis(),
            payload: payload
        )
        guard let data = try? encoder.encode(envelope) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 받은 글자를 종류별로 나눕니다. 모르는 종류나 잘못된 JSON 은 nil.
    static func decode(_ text: String) -> IncomingMessage? {
        guard let data = text.data(using: .utf8),
              let header = try? decoder.decode(MobileEnvelopeHeader.self, from: data) else {
            return nil
        }
        switch header.type {
        case MobileSignalType.mobileAlert.rawValue:
            guard let env = try? decoder.decode(MobileEnvelope<MobileAlertPayload>.self, from: data) else { return nil }
            return .alert(env.payload)
        case MobileSignalType.spotCheckRes.rawValue:
            guard let env = try? decoder.decode(MobileEnvelope<SpotCheckResPayload>.self, from: data) else { return nil }
            return .spotResult(env.payload)
        default:
            return nil
        }
    }
}

/// 허브에서 받은 메시지 종류
enum IncomingMessage {
    case alert(MobileAlertPayload)
    case spotResult(SpotCheckResPayload)
}
