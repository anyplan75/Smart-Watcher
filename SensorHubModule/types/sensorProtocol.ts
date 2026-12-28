/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * SensorHubModule — StageSentinel iPad와 주고받는 메시지 모양을 정의합니다.
 *
 * 비밀 값(비밀번호, 토큰)은 여기에 넣지 않습니다.
 * 포트는 환경 변수 SENSOR_HUB_PORT 또는 설정 객체로만 바꿉니다.
 */

/** 웹소켓으로 오가는 메시지 종류입니다. */
export type SignalType = "EVENT" | "HEARTBEAT" | "ACK" | "COMMAND";

/** 사건이 어느 감각에서 왔는지입니다. */
export type EventCategory = "VISUAL" | "AUDIO" | "SYSTEM";

/** 얼마나 급한 알림인지입니다. */
export type EventSeverity = "INFO" | "WARNING" | "CRITICAL";

/**
 * 알림을 받을 파트입니다.
 * ALL 은 모든 파트와 중앙 화면을 뜻합니다.
 * 이 모듈은 파트 장비를 직접 움직이지 않고, 담당자 확인용 알림만 보냅니다.
 */
export type AlertTarget = "AUDIO" | "LIGHTING" | "VIDEO" | "INTERCOM" | "ALL";

/** iPad가 알려 주는 감시 상태입니다. */
export type MonitorStatus = "ACTIVE" | "PAUSED";

/** 허브가 판단하는 센서 연결 상태입니다. */
export type SensorLinkState = "ONLINE" | "OFFLINE" | "UNKNOWN";

/** 기기 온도 상태입니다. */
export type ThermalStateName = "NOMINAL" | "FAIR" | "SERIOUS" | "CRITICAL";

/** 서버가 iPad에 시키는 동작입니다. 장비 제어가 아니라 센서 앱 동작입니다. */
export type CommandAction =
  | "PAUSE_DETECTION"
  | "RESUME_DETECTION"
  | "RECALIBRATE_BASELINE";

/** 모든 메시지가 공유하는 겉봉투입니다. */
export interface SignalEnvelope<TPayload> {
  id: string;
  type: SignalType;
  source: string;
  timestamp: number;
  payload: TPayload;
}

/** EVENT 본문입니다. */
export interface EventPayload {
  category: EventCategory | string;
  code: string;
  severity: EventSeverity | string;
  confidence: number;
  zone: string;
  targets: string[];
  metrics: Record<string, number>;
  message: string;
}

/** HEARTBEAT 본문입니다. iPad는 약 5초마다 보냅니다. */
export interface HeartbeatPayload {
  status: MonitorStatus | string;
  battery_pct: number;
  is_charging: boolean;
  thermal_state: ThermalStateName | string;
  fps: number;
}

/** ACK 본문입니다. 허브가 사건을 받았는지 알려 줍니다. */
export interface AckPayload {
  ref_id: string;
  accepted: boolean;
}

/** COMMAND 추가 값입니다. */
export interface CommandParams {
  duration_sec?: number;
}

/** COMMAND 본문입니다. */
export interface CommandPayload {
  action: CommandAction | string;
  params?: CommandParams;
}

/**
 * 파트 앱과 중앙 화면에 넘기는 담당자 확인용 알림입니다.
 * 음향·조명·영상 장비를 직접 켜거나 끄라는 명령이 아닙니다.
 */
export interface DispatchAlert {
  eventId: string;
  source: string;
  category: string;
  code: string;
  severity: string;
  zone: string;
  message: string;
  metrics: Record<string, number>;
  receivedAt: number;
  /** 실제로 알림을 받을 파트 목록입니다. */
  targets: AlertTarget[];
}

/** 한 대의 iPad 센서 현재 상태입니다. */
export interface SensorState {
  source: string;
  linkState: SensorLinkState;
  lastSeenAt: number;
  lastHeartbeatAt: number;
  status: string;
  batteryPct: number;
  isCharging: boolean;
  thermalState: string;
  fps: number;
  warningReason: string | null;
}

/** 허브 동작 설정입니다. 비밀 값은 없습니다. */
export interface HubConfig {
  /** 들을 주소. 기본 0.0.0.0 */
  host: string;
  /** 들을 포트. 기본 8090 (스마트큐가 8080 을 씁니다). 환경 변수 SENSOR_HUB_PORT 로도 바꿉니다. */
  port: number;
  /** 웹소켓 경로. 기본 /sensor */
  path: string;
  /** 이 시간(밀리초) 동안 연락이 없으면 OFFLINE. 기본 15000 (하트비트 3회 누락) */
  offlineAfterMs: number;
  /** 생존 감시 주기(밀리초) */
  watchdogIntervalMs: number;
  /** 기본 최소 확신도. 이보다 낮은 EVENT는 파트에 나누지 않습니다. */
  minConfidence: number;
  /** 사건 이름별 최소 확신도. 없으면 minConfidence 를 씁니다. */
  minConfidenceByCode: Record<string, number>;
  /** 최근 사건 번호 기억 최대 개수 */
  dedupeMaxIds: number;
  /** 최근 사건 번호 기억 시간(밀리초) */
  dedupeWindowMs: number;
  /** 배터리 부족 경고 기준(%) */
  lowBatteryPct: number;
}

/** 기본 설정. 현장에서는 포트만 바꿔 쓰면 됩니다. */
export const DEFAULT_HUB_CONFIG: HubConfig = {
  host: "0.0.0.0",
  port: 8090,
  path: "/sensor",
  offlineAfterMs: 15_000,
  watchdogIntervalMs: 1_000,
  minConfidence: 0.75,
  minConfidenceByCode: {},
  dedupeMaxIds: 500,
  dedupeWindowMs: 60_000,
  lowBatteryPct: 20,
};

/** 허브가 메시지에 적는 자기 이름입니다. */
export const HUB_SOURCE = "central_controller";

/** 연결 끊김 알림 문구입니다. */
export const OFFLINE_MESSAGE = "현장 감시 센서 연결 끊김";

export function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function asString(value: unknown): string | null {
  return typeof value === "string" ? value : null;
}

export function asNumber(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

export function asBoolean(value: unknown): boolean | null {
  return typeof value === "boolean" ? value : null;
}
