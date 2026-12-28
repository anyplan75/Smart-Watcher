/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * AlertDispatcher — 중복 사건과 낮은 확신도를 걸러, 파트 담당자 알림만 나눕니다.
 *
 * 중요: 이 모듈은 음향·조명·영상·인터컴 장비를 직접 제어하지 않습니다.
 * 결과는 담당자가 보고 판단할 알림(Alert)과 상태 표시뿐입니다.
 */

import {
  AlertTarget,
  DEFAULT_HUB_CONFIG,
  DispatchAlert,
  EventPayload,
  HubConfig,
} from "../types/sensorProtocol";

type SeenId = {
  id: string;
  seenAt: number;
};

export type AlertListener = (alert: DispatchAlert) => void;

export class AlertDispatcher {
  private readonly config: HubConfig;
  private readonly seen: SeenId[] = [];
  private readonly seenSet = new Set<string>();
  private listener: AlertListener | null = null;

  constructor(config: Partial<HubConfig> = {}) {
    this.config = { ...DEFAULT_HUB_CONFIG, ...config };
  }

  setListener(listener: AlertListener): void {
    this.listener = listener;
  }

  /**
   * 이미 처리한 사건 번호인지 봅니다.
   * 최대 500개 또는 최근 60초만 기억합니다.
   */
  isDuplicate(eventId: string, now = Date.now()): boolean {
    this.prune(now);
    return this.seenSet.has(eventId);
  }

  remember(eventId: string, now = Date.now()): void {
    this.prune(now);
    if (this.seenSet.has(eventId)) {
      return;
    }
    this.seen.push({ id: eventId, seenAt: now });
    this.seenSet.add(eventId);
    this.prune(now);
  }

  /**
   * 확신도가 기준 이상인지 봅니다. 항목별 기준이 있으면 그것을 씁니다.
   */
  passesConfidence(payload: EventPayload): boolean {
    const code = String(payload.code ?? "");
    const min =
      this.config.minConfidenceByCode[code] ?? this.config.minConfidence;
    const confidence = Number(payload.confidence);
    if (!Number.isFinite(confidence)) {
      return false;
    }
    return confidence >= min;
  }

  /**
   * EVENT 를 담당자 알림으로 바꿉니다.
   * CRITICAL 또는 EMERGENCY_BLACKOUT_SILENCE 이면 대상과 상관없이 ALL 로 강제합니다.
   * EMERGENCY_BLACKOUT_SILENCE 는 곡 끝에 일부러 암전하는 연출에서도 나오므로 늘 WARNING 입니다.
   * 업데이트하지 않은 iPad 앱은 아직 CRITICAL 로 보내기 때문에 여기서도 맞춥니다.
   */
  buildAlert(
    eventId: string,
    source: string,
    payload: EventPayload,
    receivedAt = Date.now()
  ): DispatchAlert {
    const code = String(payload.code ?? "");
    const isBlackoutSilence = code === "EMERGENCY_BLACKOUT_SILENCE";
    const severity = isBlackoutSilence
      ? "WARNING"
      : String(payload.severity ?? "INFO").toUpperCase();
    const forceAll = severity === "CRITICAL" || isBlackoutSilence;

    const targets = forceAll
      ? (["ALL"] as AlertTarget[])
      : this.normalizeTargets(payload.targets);

    return {
      eventId,
      source,
      category: String(payload.category ?? "SYSTEM"),
      code,
      severity,
      zone: String(payload.zone ?? ""),
      message: String(payload.message ?? ""),
      metrics: payload.metrics && typeof payload.metrics === "object" ? payload.metrics : {},
      receivedAt,
      targets,
    };
  }

  /**
   * 알림을 구독자에게 전달합니다.
   * 여기서 장비 프로토콜(OSC, Art-Net 등)을 호출하지 않습니다.
   */
  dispatch(alert: DispatchAlert): void {
    this.listener?.(alert);
  }

  /**
   * 센서 생존·온도·배터리처럼 사건 번호가 없는 상태 알림을 만듭니다.
   */
  dispatchStatusAlert(partial: Omit<DispatchAlert, "targets"> & { targets?: AlertTarget[] }): DispatchAlert {
    const alert: DispatchAlert = {
      ...partial,
      targets: partial.targets ?? ["INTERCOM", "ALL"],
    };
    // 중앙 메인 화면은 ALL 또는 별도 구독으로 받습니다.
    this.dispatch(alert);
    return alert;
  }

  private normalizeTargets(raw: unknown): AlertTarget[] {
    const allowed: AlertTarget[] = ["AUDIO", "LIGHTING", "VIDEO", "INTERCOM", "ALL"];
    if (!Array.isArray(raw) || raw.length === 0) {
      return ["ALL"];
    }
    const result: AlertTarget[] = [];
    for (const item of raw) {
      const name = String(item).toUpperCase() as AlertTarget;
      if (allowed.includes(name) && !result.includes(name)) {
        result.push(name);
      }
    }
    return result.length > 0 ? result : ["ALL"];
  }

  private prune(now: number): void {
    while (this.seen.length > 0) {
      const oldest = this.seen[0];
      const tooOld = now - oldest.seenAt > this.config.dedupeWindowMs;
      const tooMany = this.seen.length > this.config.dedupeMaxIds;
      if (!tooOld && !tooMany) {
        break;
      }
      this.seen.shift();
      if (oldest) {
        this.seenSet.delete(oldest.id);
      }
    }
  }
}
