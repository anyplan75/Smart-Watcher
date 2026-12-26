/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * SensorHubModule 2단계 — iPad(고정 감시)와 iPhone(이동형 보조)이 쓰는 확장 메시지 모양입니다.
 *
 * iPhone 앱(StageMobileEye)의 Models/MobileProtocol.swift 는 이 파일의 필드 이름과 정확히 같아야 합니다.
 * 이 신호들도 파트 장비를 직접 제어하지 않습니다. 담당자 알림과 확인용입니다.
 */

import { EventPayload, SignalEnvelope } from "./sensorProtocol";

// MARK: - 확장 EVENT (iPad → 허브, /sensor)

/** iPad가 사건과 함께 보낼 수 있는 순간 사진입니다. */
export interface EventSnapshot {
  /** JPEG 사진을 Base64 글자로 바꾼 값 */
  jpeg_base64: string;
  width?: number;
  height?: number;
}

/** 1단계 EVENT 본문에 사진과 카메라 구역을 더한 모양입니다. 둘 다 없어도 됩니다. */
export interface ExtendedEventPayload extends EventPayload {
  snapshot?: EventSnapshot;
  camera_zone?: string;
}

// MARK: - 공연 문맥

/** 지금 공연이 어떤 상태인지입니다. */
export type ActiveMode = "REHEARSAL" | "LIVE" | "INTERMISSION";

/** 조명 상태. 정해진 값 외의 글자도 받지만, 문맥 필터는 아래 값만 알아봅니다. */
export type LightingState = "NORMAL" | "BLACKOUT" | "DIM" | "FULL" | string;

/** 음향 상태. 정해진 값 외의 글자도 받지만, 문맥 필터는 아래 값만 알아봅니다. */
export type AudioState = "PLAYING" | "SILENT" | "MUTED" | string;

/** 외부 중앙 제어기나 시험 API가 알려 주는 현재 공연 문맥입니다. */
export interface ShowContext {
  cue_number: string;
  lighting_state: LightingState;
  audio_state: AudioState;
  active_mode: ActiveMode;
  /** 마지막으로 바뀐 시각(밀리초) */
  updated_at: number;
}

/** 문맥을 일부만 바꿀 때 쓰는 모양입니다. */
export type ShowContextUpdate = Partial<Omit<ShowContext, "updated_at">>;

// MARK: - /mobile 채널 (허브 ↔ iPhone)

/** /mobile 에서 오가는 메시지 종류입니다. */
export type MobileSignalType = "MOBILE_ALERT" | "SPOT_CHECK_REQ" | "SPOT_CHECK_RES";

/** 경보 카드에 붙는 공연 문맥입니다. */
export interface MobileAlertContext {
  cue_number: string;
  lighting_state: string;
  audio_state: string;
  camera_zone: string;
}

/** MOBILE_ALERT 본문 (허브 → iPhone) */
export interface MobileAlertPayload {
  ref_event_id: string;
  severity: "INFO" | "WARNING" | "CRITICAL";
  /** 목록에 보이는 한 줄 요약 */
  summary: string;
  /** 이어폰으로 읽어 줄 10초 이내 음성 안내 */
  tts_briefing: string;
  context: MobileAlertContext;
  /**
   * 사진 주소. 사진이 없으면 null.
   * 허브 공개 주소를 모르면 "/snapshots/{eventId}.jpg" 처럼 경로만 보냅니다.
   * iPhone은 지금 연결된 허브 주소에 이 경로를 붙여 내려받습니다.
   */
  snapshot_url: string | null;
}

/** 스팟 체크 위치 태그입니다. iPhone 칩과 같은 글자를 씁니다. */
export type LocationHint = "무대 좌측" | "앰프랙" | "조명 트러스" | "객석" | string;

/** SPOT_CHECK_REQ 본문 (iPhone → 허브) */
export interface SpotCheckReqPayload {
  location_hint: string;
  query_text: string;
  /** 가로 800px, 품질 70% JPEG 를 Base64 로 바꾼 값 */
  image_base64: string;
}

/** 스팟 체크 결과 상태입니다. */
export type SpotCheckStatus = "NORMAL" | "ISSUE_FOUND" | "UNCLEAR";

/** SPOT_CHECK_RES 본문 (허브 → iPhone) */
export interface SpotCheckResPayload {
  ref_id: string;
  status: SpotCheckStatus;
  /** 20자 이내 한 줄 요약 */
  summary: string;
  /** 1~2문장 음성 안내 */
  tts_briefing: string;
}

export type MobileAlertEnvelope = SignalEnvelope<MobileAlertPayload> & { type: "MOBILE_ALERT" };
export type SpotCheckReqEnvelope = SignalEnvelope<SpotCheckReqPayload> & { type: "SPOT_CHECK_REQ" };
export type SpotCheckResEnvelope = SignalEnvelope<SpotCheckResPayload> & { type: "SPOT_CHECK_RES" };

// MARK: - 2단계 설정

/** 정상 큐로 보이는 경보를 iPhone에서 어떻게 할지입니다. */
export type NormalCueAction = "SUPPRESS" | "DOWNGRADE";

/** 2단계 기능 설정입니다. 비밀 값은 없습니다. AI 키는 .env 에서만 읽습니다. */
export interface ExtendedHubOptions {
  /** iPhone 웹소켓 경로. 기본 /mobile */
  mobilePath: string;
  /** 사진 보관 방식. disk 이면 snapshotDir 에 {eventId}.jpg 로 저장합니다. */
  snapshotStorage: "disk" | "memory";
  /** 사진 저장 폴더. 기본 ./tmp_snapshots */
  snapshotDir: string;
  /** 사진 최대 보관 장수. 기본 200 */
  snapshotMaxCount: number;
  /** 사진 최대 보관 시간(밀리초). 기본 2시간 */
  snapshotMaxAgeMs: number;
  /** 사진 한 장 최대 크기(바이트) */
  snapshotMaxBytes: number;
  /** 허브 공개 주소. 예: http://192.168.0.10:8080. 비우면 경로만 보냅니다. */
  publicBaseUrl: string;
  /** 스팟 체크 AI 응답 제한 시간(밀리초). 기본 8000 */
  spotCheckTimeoutMs: number;
  /** 스팟 체크 사진 최대 크기(바이트) */
  spotCheckMaxImageBytes: number;
  /** 정상 큐 경보 처리. 기본 SUPPRESS(생략) */
  normalCueAction: NormalCueAction;
  /** iPhone 으로 보낼 최소 심각도. 기본 INFO */
  mobileMinSeverity: "INFO" | "WARNING" | "CRITICAL";
  /** iPhone 소켓 생존 확인 주기(밀리초) */
  mobilePingIntervalMs: number;
}

export const DEFAULT_EXTENDED_OPTIONS: ExtendedHubOptions = {
  mobilePath: "/mobile",
  snapshotStorage: "disk",
  snapshotDir: "./tmp_snapshots",
  snapshotMaxCount: 200,
  snapshotMaxAgeMs: 2 * 60 * 60 * 1000,
  snapshotMaxBytes: 2 * 1024 * 1024,
  publicBaseUrl: "",
  spotCheckTimeoutMs: 8_000,
  spotCheckMaxImageBytes: 4 * 1024 * 1024,
  normalCueAction: "SUPPRESS",
  mobileMinSeverity: "INFO",
  mobilePingIntervalMs: 10_000,
};

/** 스팟 체크가 늦거나 실패했을 때 iPhone에 보내는 문구입니다. */
export const SPOT_CHECK_FALLBACK_SUMMARY = "분석 지연, 육안 확인 필요";
export const SPOT_CHECK_FALLBACK_TTS = "분석이 지연되고 있습니다. 육안으로 직접 확인해 주세요.";

/** iPhone이 질의를 비워 보냈을 때 쓰는 기본 질의입니다. */
export const DEFAULT_SPOT_QUERY = "현재 상태와 이상 여부 확인";

/** 한 줄 요약 최대 글자 수 */
export const SUMMARY_MAX_CHARS = 20;

/**
 * 10초 이내로 읽히는 음성 안내 최대 글자 수.
 * 한국어 낭독은 보통 1초에 6~7음절이므로 60자를 넘기지 않습니다.
 */
export const TTS_MAX_CHARS = 60;

const SEVERITY_RANK: Record<string, number> = { INFO: 0, WARNING: 1, CRITICAL: 2 };

export function severityRank(severity: string): number {
  return SEVERITY_RANK[severity.toUpperCase()] ?? 0;
}

/** 글자 수(한글 한 글자 = 1)로 자릅니다. */
export function truncateChars(text: string, max: number): string {
  const chars = Array.from(text.trim());
  if (chars.length <= max) {
    return chars.join("");
  }
  return chars.slice(0, max).join("");
}

export function charLength(text: string): number {
  return Array.from(text).length;
}
