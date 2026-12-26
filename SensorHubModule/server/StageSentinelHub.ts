/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * StageSentinelHub — iPad 웹소켓 JSON을 받고, ACK와 센서 COMMAND만 보냅니다.
 *
 * 엔드포인트 기본값: ws://0.0.0.0:8080/sensor
 * 포트는 환경 변수 SENSOR_HUB_PORT 또는 설정으로 바꿉니다.
 *
 * 현장 감지 신호는 파트 장비의 자동 제어에 쓰지 않습니다.
 * 담당자 확인용 알림과 상태 표시로만 분배합니다.
 */

import http from "http";
import { WebSocket, WebSocketServer } from "ws";
import { AlertDispatcher } from "../core/AlertDispatcher";
import { SensorRegistry } from "../core/SensorRegistry";
import {
  AckPayload,
  asNumber,
  asString,
  CommandAction,
  CommandPayload,
  DEFAULT_HUB_CONFIG,
  DispatchAlert,
  EventPayload,
  HeartbeatPayload,
  HUB_SOURCE,
  HubConfig,
  isRecord,
  OFFLINE_MESSAGE,
  SignalType,
} from "../types/sensorProtocol";

type ClientSlot = {
  socket: WebSocket;
  source: string | null;
};

export type HubListeners = {
  onAlert?: (alert: DispatchAlert) => void;
  onLog?: (line: string) => void;
};

export class StageSentinelHub {
  readonly registry: SensorRegistry;
  readonly dispatcher: AlertDispatcher;
  readonly config: HubConfig;

  private server: http.Server | null = null;
  private wss: WebSocketServer | null = null;
  private readonly clients = new Set<ClientSlot>();
  private readonly socketsBySource = new Map<string, WebSocket>();
  private listeners: HubListeners = {};
  private seq = 0;

  constructor(config: Partial<HubConfig> = {}) {
    const envPort = Number(process.env.SENSOR_HUB_PORT);
    const merged: HubConfig = {
      ...DEFAULT_HUB_CONFIG,
      ...config,
    };
    if (!config.port && Number.isFinite(envPort) && envPort > 0) {
      merged.port = envPort;
    }
    this.config = merged;
    this.registry = new SensorRegistry(this.config);
    this.dispatcher = new AlertDispatcher(this.config);

    this.registry.setListener({
      onOffline: (state) => {
        this.log(`센서 오프라인: ${state.source}`);
        this.dispatcher.dispatchStatusAlert({
          eventId: this.nextId("sys"),
          source: state.source,
          category: "SYSTEM",
          code: "SENSOR_OFFLINE",
          severity: "CRITICAL",
          zone: "stage",
          message: OFFLINE_MESSAGE,
          metrics: {
            last_seen_at: state.lastSeenAt,
            silent_ms: Date.now() - state.lastSeenAt,
          },
          receivedAt: Date.now(),
          // 명세: INTERCOM 과 중앙 메인 화면. ALL 로 중앙 화면까지 전달합니다.
          targets: ["INTERCOM", "ALL"],
        });
      },
      onWarning: (state) => {
        this.log(`센서 경고: ${state.source} ${state.warningReason}`);
        this.dispatcher.dispatchStatusAlert({
          eventId: this.nextId("sys"),
          source: state.source,
          category: "SYSTEM",
          code: "SENSOR_WARNING",
          severity: "WARNING",
          zone: "stage",
          message: state.warningReason ?? "센서 상태 경고",
          metrics: {
            battery_pct: state.batteryPct,
            is_charging: state.isCharging ? 1 : 0,
          },
          receivedAt: Date.now(),
          targets: ["INTERCOM", "ALL"],
        });
      },
    });

    this.dispatcher.setListener((alert) => {
      this.listeners.onAlert?.(alert);
    });
  }

  setListeners(listeners: HubListeners): void {
    this.listeners = listeners;
  }

  /** 웹소켓 서버를 켭니다. */
  start(): Promise<void> {
    return new Promise((resolve, reject) => {
      this.server = http.createServer((_req, res) => {
        res.writeHead(200, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("StageSentinelHub");
      });

      this.wss = new WebSocketServer({ noServer: true });

      this.server.on("upgrade", (req, socket, head) => {
        const url = req.url ?? "";
        const pathOnly = url.split("?")[0];
        if (pathOnly !== this.config.path) {
          socket.destroy();
          return;
        }
        this.wss?.handleUpgrade(req, socket, head, (ws) => {
          this.wss?.emit("connection", ws, req);
        });
      });

      this.wss.on("connection", (socket) => {
        this.handleConnection(socket);
      });

      this.server.once("error", reject);
      this.server.listen(this.config.port, this.config.host, () => {
        this.registry.startWatchdog();
        this.log(
          `SensorHub 시작 ws://${this.config.host}:${this.config.port}${this.config.path}`
        );
        resolve();
      });
    });
  }

  stop(): Promise<void> {
    this.registry.stopWatchdog();
    for (const slot of this.clients) {
      try {
        slot.socket.close();
      } catch {
        // 이미 닫힌 소켓은 무시합니다.
      }
    }
    this.clients.clear();
    this.socketsBySource.clear();

    return new Promise((resolve) => {
      this.wss?.close();
      if (!this.server) {
        resolve();
        return;
      }
      this.server.close(() => resolve());
      this.server = null;
    });
  }

  /**
   * 특정 센서 또는 전체 센서의 감지를 잠시 멈춥니다.
   * iPad 앱 동작만 바꾸며, 파트 장비는 건드리지 않습니다.
   */
  pauseDetection(source: string | "ALL", durationSec?: number): void {
    this.sendCommand(source, "PAUSE_DETECTION", durationSec != null ? { duration_sec: durationSec } : undefined);
  }

  resumeDetection(source: string | "ALL"): void {
    this.sendCommand(source, "RESUME_DETECTION");
  }

  recalibrateBaseline(source: string | "ALL"): void {
    this.sendCommand(source, "RECALIBRATE_BASELINE");
  }

  private handleConnection(socket: WebSocket): void {
    const slot: ClientSlot = { socket, source: null };
    this.clients.add(slot);
    this.log("센서 소켓 연결");

    socket.on("message", (data) => {
      const text = typeof data === "string" ? data : data.toString("utf8");
      this.handleRawMessage(slot, text);
    });

    socket.on("close", () => {
      this.clients.delete(slot);
      if (slot.source) {
        const current = this.socketsBySource.get(slot.source);
        if (current === socket) {
          this.socketsBySource.delete(slot.source);
        }
        this.registry.markSocketClosed(slot.source);
      }
      this.log(`센서 소켓 종료${slot.source ? `: ${slot.source}` : ""}`);
    });

    socket.on("error", (err) => {
      this.log(`센서 소켓 오류: ${err.message}`);
    });
  }

  /**
   * UTF-8 JSON 한 통을 검사하고 종류별로 처리합니다.
   * 잘못된 형식은 서버를 죽이지 않고 로그만 남깁니다.
   */
  private handleRawMessage(slot: ClientSlot, text: string): void {
    let parsed: unknown;
    try {
      parsed = JSON.parse(text);
    } catch {
      this.log("잘못된 JSON 이라 무시합니다");
      return;
    }

    if (!isRecord(parsed)) {
      this.log("메시지 겉봉투가 객체가 아니라 무시합니다");
      return;
    }

    const id = asString(parsed.id);
    const type = asString(parsed.type) as SignalType | null;
    const source = asString(parsed.source);
    const timestamp = asNumber(parsed.timestamp);
    const payload = parsed.payload;

    if (!id || !type || !source || timestamp == null || !isRecord(payload)) {
      this.log("id/type/source/timestamp/payload 가 빠져 무시합니다");
      return;
    }

    slot.source = source;
    this.socketsBySource.set(source, slot.socket);
    this.registry.touch(source);

    if (type === "HEARTBEAT") {
      const heartbeat = this.readHeartbeat(payload);
      if (!heartbeat) {
        this.log(`HEARTBEAT 형식이 올바르지 않습니다: ${source}`);
        return;
      }
      this.registry.applyHeartbeat(source, heartbeat);
      return;
    }

    if (type === "EVENT") {
      this.handleEvent(slot.socket, id, source, payload);
      return;
    }

    // ACK/COMMAND 를 iPad가 보낼 일은 거의 없지만, 서버는 죽지 않게 로그만 합니다.
    this.log(`처리하지 않는 메시지 종류: ${type}`);
  }

  private handleEvent(
    socket: WebSocket,
    id: string,
    source: string,
    rawPayload: Record<string, unknown>
  ): void {
    const payload = this.readEvent(rawPayload);
    if (!payload) {
      this.log(`EVENT payload 형식이 올바르지 않습니다: ${id}`);
      return;
    }

    const duplicate = this.dispatcher.isDuplicate(id);
    // 유효한 EVENT 에는 즉시 ACK. 중복이어도 수신 확인은 보냅니다.
    this.sendAck(socket, id, true);

    if (duplicate) {
      this.log(`같은 사건 번호라 다시 나누지 않습니다: ${id}`);
      return;
    }
    this.dispatcher.remember(id);

    if (!this.dispatcher.passesConfidence(payload)) {
      this.log(
        `확신도 부족으로 분배하지 않습니다: ${payload.code} (${payload.confidence})`
      );
      return;
    }

    const alert = this.dispatcher.buildAlert(id, source, payload);
    this.log(
      `담당자 알림 분배: ${alert.code} → ${alert.targets.join(",")} (장비 제어 없음)`
    );
    this.dispatcher.dispatch(alert);
  }

  private sendAck(socket: WebSocket, refId: string, accepted: boolean): void {
    const payload: AckPayload = { ref_id: refId, accepted };
    const envelope = {
      id: this.nextId("ack"),
      type: "ACK",
      source: HUB_SOURCE,
      timestamp: Date.now(),
      payload,
    };
    this.safeSend(socket, envelope);
  }

  private sendCommand(
    source: string | "ALL",
    action: CommandAction,
    params?: CommandPayload["params"]
  ): void {
    const envelope = {
      id: this.nextId("cmd"),
      type: "COMMAND",
      source: HUB_SOURCE,
      timestamp: Date.now(),
      payload: {
        action,
        params: params ?? {},
      } satisfies CommandPayload,
    };

    if (source === "ALL") {
      for (const socket of this.socketsBySource.values()) {
        this.safeSend(socket, envelope);
      }
      this.log(`COMMAND ${action} → 전체 센서`);
      return;
    }

    const socket = this.socketsBySource.get(source);
    if (!socket) {
      this.log(`COMMAND 대상 센서가 연결되어 있지 않습니다: ${source}`);
      return;
    }
    this.safeSend(socket, envelope);
    this.log(`COMMAND ${action} → ${source}`);
  }

  private safeSend(socket: WebSocket, envelope: unknown): void {
    if (socket.readyState !== WebSocket.OPEN) {
      return;
    }
    try {
      socket.send(JSON.stringify(envelope));
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      this.log(`전송 실패: ${message}`);
    }
  }

  private readHeartbeat(payload: Record<string, unknown>): HeartbeatPayload | null {
    const status = asString(payload.status);
    const battery = asNumber(payload.battery_pct);
    const charging = payload.is_charging;
    const thermal = asString(payload.thermal_state);
    const fps = asNumber(payload.fps);
    if (!status || battery == null || typeof charging !== "boolean" || !thermal || fps == null) {
      return null;
    }
    return {
      status,
      battery_pct: battery,
      is_charging: charging,
      thermal_state: thermal,
      fps,
    };
  }

  private readEvent(payload: Record<string, unknown>): EventPayload | null {
    const category = asString(payload.category);
    const code = asString(payload.code);
    const severity = asString(payload.severity);
    const confidence = asNumber(payload.confidence);
    const zone = asString(payload.zone) ?? "";
    const message = asString(payload.message) ?? "";
    const targets = Array.isArray(payload.targets)
      ? payload.targets.map((item) => String(item))
      : [];
    const metrics: Record<string, number> = {};
    if (isRecord(payload.metrics)) {
      for (const [key, value] of Object.entries(payload.metrics)) {
        if (typeof value === "number" && Number.isFinite(value)) {
          metrics[key] = value;
        }
      }
    }
    if (!category || !code || !severity || confidence == null) {
      return null;
    }
    return { category, code, severity, confidence, zone, targets, metrics, message };
  }

  private nextId(prefix: string): string {
    this.seq += 1;
    return `${prefix}_${Date.now()}_${String(this.seq).padStart(2, "0")}`;
  }

  private log(line: string): void {
    const text = `[SensorHub] ${line}`;
    if (this.listeners.onLog) {
      this.listeners.onLog(text);
    } else {
      console.log(text);
    }
  }
}

/** 단독 실행: node dist/server/StageSentinelHub.js */
if (require.main === module) {
  const hub = new StageSentinelHub();
  hub.start().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
