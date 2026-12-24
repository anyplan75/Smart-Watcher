/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * SensorRegistry — 여러 iPad 센서의 생존 상태와 배터리·온도를 기억합니다.
 *
 * 하트비트(생존 신호)가 15초 동안 없으면 OFFLINE 으로 바꿉니다.
 * 이 정보는 담당자 화면용이며, 파트 장비를 직접 제어하지 않습니다.
 */

import {
  DEFAULT_HUB_CONFIG,
  HeartbeatPayload,
  HubConfig,
  SensorState,
} from "../types/sensorProtocol";

export type RegistryListener = {
  /** 센서가 오프라인이 되었을 때 */
  onOffline?: (state: SensorState) => void;
  /** 온도·배터리 경고가 새로 생겼을 때 */
  onWarning?: (state: SensorState) => void;
  /** 상태가 바뀔 때마다 */
  onChange?: (state: SensorState) => void;
};

export class SensorRegistry {
  private readonly sensors = new Map<string, SensorState>();
  private readonly config: HubConfig;
  private watchdog: ReturnType<typeof setInterval> | null = null;
  private listener: RegistryListener = {};

  constructor(config: Partial<HubConfig> = {}) {
    this.config = { ...DEFAULT_HUB_CONFIG, ...config };
  }

  setListener(listener: RegistryListener): void {
    this.listener = listener;
  }

  /** 생존 감시를 시작합니다. */
  startWatchdog(): void {
    if (this.watchdog) {
      return;
    }
    this.watchdog = setInterval(() => {
      this.checkOffline();
    }, this.config.watchdogIntervalMs);
    // 테스트가 끝나도 타이머 때문에 프로세스가 안 죽지 않게 합니다.
    if (typeof this.watchdog.unref === "function") {
      this.watchdog.unref();
    }
  }

  stopWatchdog(): void {
    if (this.watchdog) {
      clearInterval(this.watchdog);
      this.watchdog = null;
    }
  }

  get(source: string): SensorState | undefined {
    return this.sensors.get(source);
  }

  getAll(): SensorState[] {
    return Array.from(this.sensors.values());
  }

  /**
   * 어떤 메시지든 해당 source 에서 왔다면 마지막 연락 시각을 갱신합니다.
   * 처음 보는 센서는 ONLINE 으로 등록합니다.
   */
  touch(source: string, now = Date.now()): SensorState {
    const existing = this.sensors.get(source);
    if (!existing) {
      const created: SensorState = {
        source,
        linkState: "ONLINE",
        lastSeenAt: now,
        lastHeartbeatAt: 0,
        status: "UNKNOWN",
        batteryPct: 0,
        isCharging: false,
        thermalState: "NOMINAL",
        fps: 0,
        warningReason: null,
      };
      this.sensors.set(source, created);
      this.listener.onChange?.(created);
      return created;
    }

    const wasOffline = existing.linkState === "OFFLINE";
    existing.lastSeenAt = now;
    existing.linkState = "ONLINE";
    if (wasOffline) {
      this.listener.onChange?.(existing);
    }
    return existing;
  }

  /**
   * HEARTBEAT 내용으로 배터리, 충전, 온도, fps, 감시 상태를 갱신합니다.
   */
  applyHeartbeat(source: string, payload: HeartbeatPayload, now = Date.now()): SensorState {
    const state = this.touch(source, now);
    state.lastHeartbeatAt = now;
    state.status = String(payload.status ?? state.status);
    state.batteryPct = Number(payload.battery_pct ?? state.batteryPct);
    state.isCharging = Boolean(payload.is_charging);
    state.thermalState = String(payload.thermal_state ?? state.thermalState);
    state.fps = Number(payload.fps ?? state.fps);

    const previousWarning = state.warningReason;
    state.warningReason = this.evaluateWarning(state);

    this.listener.onChange?.(state);

    if (state.warningReason && state.warningReason !== previousWarning) {
      this.listener.onWarning?.(state);
    }
    return state;
  }

  /** 소켓이 바로 끊겨도, 명세대로 15초 생존 감시가 최종 판단합니다. */
  markSocketClosed(source: string, now = Date.now()): void {
    const state = this.sensors.get(source);
    if (!state) {
      return;
    }
    // 마지막 연락 시각은 유지하고, 감시 타이머가 15초를 넘기면 OFFLINE 처리합니다.
    state.lastSeenAt = state.lastSeenAt || now;
  }

  private checkOffline(now = Date.now()): void {
    for (const state of this.sensors.values()) {
      if (state.linkState === "OFFLINE") {
        continue;
      }
      if (state.lastSeenAt <= 0) {
        continue;
      }
      if (now - state.lastSeenAt >= this.config.offlineAfterMs) {
        state.linkState = "OFFLINE";
        this.listener.onChange?.(state);
        this.listener.onOffline?.(state);
      }
    }
  }

  /**
   * 온도 SERIOUS/CRITICAL 이거나, 충전 중이 아니면서 배터리 20% 이하면 경고 문구를 만듭니다.
   */
  private evaluateWarning(state: SensorState): string | null {
    const thermal = state.thermalState.toUpperCase();
    if (thermal === "SERIOUS" || thermal === "CRITICAL") {
      return `센서 온도 경고: ${thermal}`;
    }
    if (!state.isCharging && state.batteryPct <= this.config.lowBatteryPct) {
      return `센서 배터리 부족: ${state.batteryPct}% (충전 안 됨)`;
    }
    return null;
  }
}
