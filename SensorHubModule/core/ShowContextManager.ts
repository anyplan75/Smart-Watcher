/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * ShowContextManager — 지금 공연 문맥(큐 번호, 조명·음향 상태, 공연 모드)을 기억하고,
 * 문맥상 정상 진행인 경보는 iPhone 에서 생략하거나 INFO 로 낮춥니다.
 * 남은 경보에는 큐 번호와 구역을 붙여 한 줄 요약과 10초 이내 음성 안내를 만듭니다.
 *
 * 문맥은 외부 중앙 제어기(update 호출)나 시험용 HTTP API(POST /context)로 받습니다.
 */

import { DispatchAlert } from "../types/sensorProtocol";
import {
  ActiveMode,
  MobileAlertPayload,
  NormalCueAction,
  ShowContext,
  ShowContextUpdate,
  SUMMARY_MAX_CHARS,
  TTS_MAX_CHARS,
  truncateChars,
} from "../types/extendedProtocol";

const ACTIVE_MODES: ActiveMode[] = ["REHEARSAL", "LIVE", "INTERMISSION"];

/** 사건 이름을 짧은 한국어로 바꿉니다. 요약과 음성 안내에 씁니다. */
const CODE_LABELS: Record<string, string> = {
  STAGE_BLACKOUT: "무대 암전",
  STAGE_LIGHT_ON: "조명 켜짐",
  MOTION_ENTER: "움직임 감지",
  SONG_END_SILENCE: "곡 종료 침묵",
  APPLAUSE_SURGE: "박수 급증",
  FEEDBACK_DETECTED: "하울링",
  SUDDEN_NOISE: "순간 폭음",
  EMERGENCY_BLACKOUT_SILENCE: "암전·침묵",
  SENSOR_OFFLINE: "센서 연결 끊김",
  SENSOR_WARNING: "센서 상태 경고",
};

/**
 * 허브에만 기록하고 iPhone 에는 보내지 않는 사건입니다. 설정이나 문맥과 상관없습니다.
 * 움직임 사라짐은 배우가 잠깐 멈춰 서도 나와서 경보로는 너무 잦습니다.
 */
const HUB_ONLY_CODES: readonly string[] = ["MOTION_EXIT"];

/** 구역 이름을 쉬운 한국어로 바꿉니다. 모르는 구역은 그대로 씁니다. */
const ZONE_LABELS: Record<string, string> = {
  stage: "무대",
  house: "객석",
};

export type ContextDecision = {
  /** SEND: 그대로, DOWNGRADE: INFO 로 낮춰 보냄, SUPPRESS: iPhone 에 보내지 않음 */
  action: "SEND" | "DOWNGRADE" | "SUPPRESS";
  severity: "INFO" | "WARNING" | "CRITICAL";
  reason: string | null;
};

export type ContextUpdateResult =
  | { ok: true; context: ShowContext }
  | { ok: false; reason: string };

export class ShowContextManager {
  private context: ShowContext;
  private readonly normalCueAction: NormalCueAction;
  private listener: ((context: ShowContext) => void) | null = null;

  constructor(normalCueAction: NormalCueAction = "SUPPRESS", initial: ShowContextUpdate = {}) {
    this.normalCueAction = normalCueAction;
    this.context = {
      cue_number: "-",
      lighting_state: "NORMAL",
      audio_state: "PLAYING",
      active_mode: "LIVE",
      updated_at: Date.now(),
    };
    if (Object.keys(initial).length > 0) {
      this.update(initial);
    }
  }

  onChange(listener: (context: ShowContext) => void): void {
    this.listener = listener;
  }

  get(): ShowContext {
    return { ...this.context };
  }

  /**
   * 문맥 일부를 바꿉니다. 모르는 칸은 무시하고, 잘못된 값이면 바꾸지 않습니다.
   */
  update(raw: unknown, now = Date.now()): ContextUpdateResult {
    if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
      return { ok: false, reason: "문맥 값은 객체여야 합니다" };
    }
    const input = raw as Record<string, unknown>;
    const next: ShowContext = { ...this.context };

    if (input.cue_number !== undefined) {
      if (typeof input.cue_number !== "string" && typeof input.cue_number !== "number") {
        return { ok: false, reason: "cue_number 는 글자나 숫자여야 합니다" };
      }
      next.cue_number = truncateChars(String(input.cue_number), 16) || "-";
    }
    if (input.lighting_state !== undefined) {
      if (typeof input.lighting_state !== "string") {
        return { ok: false, reason: "lighting_state 는 글자여야 합니다" };
      }
      next.lighting_state = input.lighting_state.trim().toUpperCase();
    }
    if (input.audio_state !== undefined) {
      if (typeof input.audio_state !== "string") {
        return { ok: false, reason: "audio_state 는 글자여야 합니다" };
      }
      next.audio_state = input.audio_state.trim().toUpperCase();
    }
    if (input.active_mode !== undefined) {
      const mode = String(input.active_mode).trim().toUpperCase() as ActiveMode;
      if (!ACTIVE_MODES.includes(mode)) {
        return { ok: false, reason: "active_mode 는 REHEARSAL, LIVE, INTERMISSION 중 하나여야 합니다" };
      }
      next.active_mode = mode;
    }

    next.updated_at = now;
    this.context = next;
    this.listener?.(this.get());
    return { ok: true, context: this.get() };
  }

  /**
   * 문맥 기반 오탐 필터입니다.
   * CRITICAL 은 안전을 위해 어떤 문맥에서도 생략하거나 낮추지 않습니다.
   */
  evaluate(alert: DispatchAlert): ContextDecision {
    const severity = normalizeSeverity(alert.severity);
    if (HUB_ONLY_CODES.includes(alert.code)) {
      return { action: "SUPPRESS", severity, reason: "허브에만 기록하는 사건입니다" };
    }
    if (severity === "CRITICAL") {
      return { action: "SEND", severity, reason: null };
    }

    const reason = this.normalCueReason(alert.code);
    if (!reason) {
      return { action: "SEND", severity, reason: null };
    }
    if (this.normalCueAction === "DOWNGRADE") {
      return { action: "DOWNGRADE", severity: "INFO", reason };
    }
    return { action: "SUPPRESS", severity, reason };
  }

  /**
   * iPhone 용 MOBILE_ALERT 본문을 만듭니다.
   * 요약은 20자 이내, 음성 안내는 10초 이내(60자 이내)로 맞춥니다.
   */
  buildMobileAlert(
    alert: DispatchAlert,
    decision: ContextDecision,
    cameraZone: string | null,
    snapshotUrl: string | null
  ): MobileAlertPayload {
    const ctx = this.context;
    const label = CODE_LABELS[alert.code] ?? alert.code;
    const zoneRaw = cameraZone ?? alert.zone ?? "";
    const zoneLabel = ZONE_LABELS[zoneRaw] ?? zoneRaw;
    const cueText = ctx.cue_number && ctx.cue_number !== "-" ? `큐 ${ctx.cue_number}` : "큐 없음";

    const summary = truncateChars(
      [cueText, label, zoneLabel].filter((part) => part.length > 0).join(" · "),
      SUMMARY_MAX_CHARS
    );

    const urgency =
      decision.severity === "CRITICAL" ? "긴급." : decision.severity === "WARNING" ? "주의." : "참고.";
    const where = zoneLabel ? `${zoneLabel}에서 ` : "";
    const ttsRaw = `${urgency} ${cueText}, ${where}${label}. 확인해 주세요.`;

    return {
      ref_event_id: alert.eventId,
      severity: decision.severity,
      summary,
      tts_briefing: truncateChars(ttsRaw, TTS_MAX_CHARS),
      context: {
        cue_number: ctx.cue_number,
        lighting_state: ctx.lighting_state,
        audio_state: ctx.audio_state,
        camera_zone: zoneRaw,
      },
      snapshot_url: snapshotUrl,
    };
  }

  /** 스팟 체크 AI 에 넘길 문맥 설명 한 줄입니다. */
  describeForPrompt(): string {
    const ctx = this.context;
    return `큐 번호=${ctx.cue_number}, 조명 상태=${ctx.lighting_state}, 음향 상태=${ctx.audio_state}, 공연 모드=${ctx.active_mode}`;
  }

  /** 문맥상 계획된 진행으로 보이면 그 이유를, 아니면 null 을 돌려줍니다. */
  private normalCueReason(code: string): string | null {
    const ctx = this.context;
    if (code === "STAGE_BLACKOUT" && ctx.lighting_state === "BLACKOUT") {
      return "조명 상태가 이미 BLACKOUT 이라 정상 큐 진행으로 봅니다";
    }
    if (code === "STAGE_LIGHT_ON" && (ctx.lighting_state === "NORMAL" || ctx.lighting_state === "FULL")) {
      return "조명 상태가 이미 켜짐이라 정상 큐 진행으로 봅니다";
    }
    if (code === "SONG_END_SILENCE" && (ctx.audio_state === "SILENT" || ctx.audio_state === "MUTED")) {
      return "음향 상태가 이미 무음이라 정상 큐 진행으로 봅니다";
    }
    if (
      ctx.active_mode === "INTERMISSION" &&
      (code === "MOTION_ENTER" || code === "APPLAUSE_SURGE")
    ) {
      return "휴식 시간의 움직임·박수는 정상으로 봅니다";
    }
    return null;
  }
}

function normalizeSeverity(raw: string): "INFO" | "WARNING" | "CRITICAL" {
  const upper = String(raw).toUpperCase();
  if (upper === "CRITICAL" || upper === "WARNING") {
    return upper;
  }
  return "INFO";
}
