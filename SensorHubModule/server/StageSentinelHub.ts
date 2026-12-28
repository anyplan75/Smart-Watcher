/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * StageSentinelHub — 현장 감시 허브입니다.
 *
 * 한 포트(기본 8090)에서 아래를 함께 엽니다.
 * - ws://0.0.0.0:8090/sensor : iPad(StageSentinel) 수신, ACK, 센서 COMMAND
 * - ws://0.0.0.0:8090/mobile : iPhone(StageMobileEye)에 MOBILE_ALERT 방송, SPOT_CHECK_REQ/RES
 * - GET  /snapshots/{eventId}.jpg : 사건 사진 내려받기 (iPhone 지연 로딩)
 * - GET  /context, POST /context : 공연 문맥 조회·갱신 (외부 중앙 제어기·시험용)
 * - GET  /health : 살아 있는지 확인
 *
 * 포트는 환경 변수 SENSOR_HUB_PORT 또는 설정으로 바꿉니다.
 * 현장 감지 신호는 파트 장비의 자동 제어에 쓰지 않습니다. 담당자 확인용 알림과 상태 표시로만 분배합니다.
 */

import http from "http";
import { WebSocket, WebSocketServer } from "ws";
import { AlertDispatcher } from "../core/AlertDispatcher";
import { createSuggestionSenderFromEnv, CueSuggestionSender } from "../core/CueSuggestionSender";
import { loadSecretFile } from "../core/secretConfig";
import { SensorRegistry } from "../core/SensorRegistry";
import { ShowContextManager } from "../core/ShowContextManager";
import { SnapshotStore } from "../core/SnapshotStore";
import {
  createVisionAdapterFromEnv,
  SPOT_CHECK_INSTRUCTION,
  SpotCheckAnalyzer,
  SpotCheckOutcome,
  VisionAdapter,
} from "../core/SpotCheckAnalyzer";
import {
  DEFAULT_EXTENDED_OPTIONS,
  ExtendedEventPayload,
  ExtendedHubOptions,
  MobileAlertPayload,
  severityRank,
  SPOT_CHECK_FALLBACK_SUMMARY,
  SPOT_CHECK_FALLBACK_TTS,
  SpotCheckReqPayload,
  SpotCheckResPayload,
} from "../types/extendedProtocol";
import {
  AckPayload,
  asNumber,
  asString,
  CommandAction,
  CommandPayload,
  DEFAULT_HUB_CONFIG,
  DispatchAlert,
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

type MobileSlot = {
  socket: WebSocket;
  source: string | null;
  alive: boolean;
};

/** 사건 하나에 딸린 사진·카메라 구역 정보입니다. 분배 직전에만 잠깐 들고 있습니다. */
type EventExtras = {
  cameraZone: string | null;
  snapshotUrl: string | null;
};

export type HubListeners = {
  onAlert?: (alert: DispatchAlert) => void;
  onMobileAlert?: (payload: MobileAlertPayload) => void;
  onSpotCheck?: (outcome: SpotCheckOutcome) => void;
  onLog?: (line: string) => void;
};

export type HubOptions = Partial<ExtendedHubOptions> & {
  /** 비전 AI 어댑터를 직접 넣을 때 씁니다. 없으면 .env 를 읽어 고르고, 키가 없으면 모의 어댑터입니다. */
  visionAdapter?: VisionAdapter;
  /** 스마트큐 제안 전송기를 직접 넣을 때 씁니다. null 이면 끕니다. 없으면 .env 설정을 따르고, 기본은 꺼짐입니다. */
  suggestionSender?: CueSuggestionSender | null;
};

/** 동시에 돌릴 수 있는 스팟 체크 수. 넘치면 바로 "분석 지연" 으로 답합니다. */
const MAX_CONCURRENT_SPOT_CHECKS = 4;
/** POST /context 본문 최대 크기 */
const MAX_CONTEXT_BODY_BYTES = 16 * 1024;

export class StageSentinelHub {
  readonly registry: SensorRegistry;
  readonly dispatcher: AlertDispatcher;
  readonly config: HubConfig;
  readonly options: ExtendedHubOptions;
  readonly snapshots: SnapshotStore;
  readonly showContext: ShowContextManager;
  readonly analyzer: SpotCheckAnalyzer;

  private server: http.Server | null = null;
  private sensorWss: WebSocketServer | null = null;
  private mobileWss: WebSocketServer | null = null;
  private readonly clients = new Set<ClientSlot>();
  private readonly socketsBySource = new Map<string, WebSocket>();
  private readonly mobileClients = new Set<MobileSlot>();
  private readonly suggestionSender: CueSuggestionSender | null;
  private readonly eventExtras = new Map<string, EventExtras>();
  private mobilePingTimer: ReturnType<typeof setInterval> | null = null;
  private runningSpotChecks = 0;
  private listeners: HubListeners = {};
  private seq = 0;

  constructor(config: Partial<HubConfig> = {}, options: HubOptions = {}) {
    const { visionAdapter, suggestionSender, ...extended } = options;
    if (!visionAdapter) {
      // 비밀 파일(.env)은 여기서만 읽습니다. 값은 기록하지 않습니다.
      loadSecretFile();
    }
    const envPort = Number(process.env.SENSOR_HUB_PORT);
    const merged: HubConfig = {
      ...DEFAULT_HUB_CONFIG,
      ...config,
    };
    if (!config.port && Number.isFinite(envPort) && envPort > 0) {
      merged.port = envPort;
    }
    this.config = merged;

    this.options = { ...DEFAULT_EXTENDED_OPTIONS, ...extended };

    this.registry = new SensorRegistry(this.config);
    this.dispatcher = new AlertDispatcher(this.config);
    this.snapshots = new SnapshotStore(this.options);
    this.showContext = new ShowContextManager(this.options.normalCueAction);

    this.analyzer = new SpotCheckAnalyzer(
      visionAdapter ?? createVisionAdapterFromEnv(),
      this.options.spotCheckTimeoutMs,
      this.options.spotCheckMaxImageBytes
    );

    this.suggestionSender =
      suggestionSender !== undefined
        ? suggestionSender
        : createSuggestionSenderFromEnv(process.env, (line) => this.log(line));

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
      this.publishMobileAlert(alert);
      // 휴식 시간의 움직임·박수·음악 정지는 큐 신호가 아닙니다.
      if (this.showContext.get().active_mode !== "INTERMISSION") {
        void this.suggestionSender?.send(alert);
      }
    });
  }

  setListeners(listeners: HubListeners): void {
    this.listeners = listeners;
  }

  /** 지금 /mobile 에 붙어 있는 iPhone 수 */
  get mobileClientCount(): number {
    return this.mobileClients.size;
  }

  /** 웹소켓·HTTP 서버를 켭니다. */
  start(): Promise<void> {
    return new Promise((resolve, reject) => {
      this.server = http.createServer((req, res) => {
        this.handleHttp(req, res);
      });

      // iPad 사진이 붙을 수 있어 /sensor 는 4MB, iPhone 사진은 6MB 까지 받습니다.
      this.sensorWss = new WebSocketServer({ noServer: true, maxPayload: 4 * 1024 * 1024 });
      this.mobileWss = new WebSocketServer({ noServer: true, maxPayload: 6 * 1024 * 1024 });

      this.server.on("upgrade", (req, socket, head) => {
        const pathOnly = (req.url ?? "").split("?")[0];
        if (pathOnly === this.config.path) {
          this.sensorWss?.handleUpgrade(req, socket, head, (ws) => {
            this.sensorWss?.emit("connection", ws, req);
          });
          return;
        }
        if (pathOnly === this.options.mobilePath) {
          this.mobileWss?.handleUpgrade(req, socket, head, (ws) => {
            this.mobileWss?.emit("connection", ws, req);
          });
          return;
        }
        socket.destroy();
      });

      this.sensorWss.on("connection", (socket) => {
        this.handleConnection(socket);
      });
      this.mobileWss.on("connection", (socket) => {
        this.handleMobileConnection(socket);
      });

      this.server.once("error", reject);
      this.server.listen(this.config.port, this.config.host, () => {
        this.registry.startWatchdog();
        this.snapshots.startAutoCleanup();
        this.startMobilePing();
        this.log(
          `SensorHub 시작 ws://${this.config.host}:${this.config.port}${this.config.path} · ${this.options.mobilePath} · 비전 어댑터=${this.analyzer.adapterName} · 스마트큐 제안=${this.suggestionSender ? "켜짐" : "꺼짐"}`
        );
        resolve();
      });
    });
  }

  stop(): Promise<void> {
    this.registry.stopWatchdog();
    this.snapshots.stopAutoCleanup();
    if (this.mobilePingTimer) {
      clearInterval(this.mobilePingTimer);
      this.mobilePingTimer = null;
    }
    for (const slot of this.clients) {
      try {
        slot.socket.close();
      } catch {
        // 이미 닫힌 소켓은 무시합니다.
      }
    }
    for (const slot of this.mobileClients) {
      try {
        slot.socket.close();
      } catch {
        // 이미 닫힌 소켓은 무시합니다.
      }
    }
    this.clients.clear();
    this.socketsBySource.clear();
    this.mobileClients.clear();
    if (this.options.snapshotStorage === "disk") {
      this.snapshots.clear();
    }

    return new Promise((resolve) => {
      this.sensorWss?.close();
      this.mobileWss?.close();
      if (!this.server) {
        resolve();
        return;
      }
      this.server.close(() => resolve());
      this.server.closeAllConnections?.();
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

  // MARK: - HTTP (사진, 문맥, 상태)

  private handleHttp(req: http.IncomingMessage, res: http.ServerResponse): void {
    try {
      if (this.snapshots.handleHttp(req, res)) {
        return;
      }
      const pathOnly = (req.url ?? "").split("?")[0];

      if (pathOnly === "/context") {
        this.handleContextHttp(req, res);
        return;
      }
      if (pathOnly === "/health") {
        this.sendJson(res, 200, {
          ok: true,
          sensors: this.registry.getAll().map((s) => ({ source: s.source, link: s.linkState })),
          mobile_clients: this.mobileClients.size,
          vision_adapter: this.analyzer.adapterName,
          smartq_suggestion: {
            enabled: this.suggestionSender !== null,
            last: this.suggestionSender?.lastOutcome ?? null,
          },
        });
        return;
      }
      if (pathOnly === "/") {
        res.writeHead(200, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("StageSentinelHub");
        return;
      }
      res.writeHead(404);
      res.end();
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      this.log(`HTTP 처리 오류: ${message}`);
      if (!res.headersSent) {
        res.writeHead(500);
      }
      res.end();
    }
  }

  private handleContextHttp(req: http.IncomingMessage, res: http.ServerResponse): void {
    if (req.method === "GET") {
      this.sendJson(res, 200, this.showContext.get());
      return;
    }
    if (req.method !== "POST") {
      res.writeHead(405, { Allow: "GET, POST" });
      res.end();
      return;
    }

    let size = 0;
    const chunks: Buffer[] = [];
    let aborted = false;
    req.on("data", (chunk: Buffer) => {
      size += chunk.length;
      if (size > MAX_CONTEXT_BODY_BYTES) {
        aborted = true;
        this.sendJson(res, 413, { ok: false, reason: "문맥 본문이 너무 큽니다" });
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      if (aborted) {
        return;
      }
      let body: unknown;
      try {
        body = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      } catch {
        this.sendJson(res, 400, { ok: false, reason: "JSON 형식이 아닙니다" });
        return;
      }
      const result = this.updateShowContext(body);
      this.sendJson(res, result.ok ? 200 : 400, result);
    });
  }

  /** 외부 중앙 제어기가 직접 부를 수 있는 문맥 갱신 통로입니다. */
  updateShowContext(update: unknown): ReturnType<ShowContextManager["update"]> {
    const result = this.showContext.update(update);
    if (result.ok) {
      const ctx = result.context;
      this.log(
        `공연 문맥 갱신: 큐=${ctx.cue_number} 조명=${ctx.lighting_state} 음향=${ctx.audio_state} 모드=${ctx.active_mode}`
      );
    } else {
      this.log(`공연 문맥 갱신 거절: ${result.reason}`);
    }
    return result;
  }

  private sendJson(res: http.ServerResponse, status: number, body: unknown): void {
    if (res.headersSent) {
      return;
    }
    const text = JSON.stringify(body);
    res.writeHead(status, {
      "Content-Type": "application/json; charset=utf-8",
      "Content-Length": Buffer.byteLength(text),
    });
    res.end(text);
  }

  // MARK: - /sensor (iPad)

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
    const envelope = this.parseEnvelope(text);
    if (!envelope) {
      return;
    }
    const { id, type, source, payload } = envelope;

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

    let snapshotUrl: string | null = null;
    if (payload.snapshot) {
      const saved = this.snapshots.saveBase64(id, payload.snapshot.jpeg_base64);
      if (saved.ok) {
        snapshotUrl = this.snapshots.urlFor(id);
        this.log(`사건 사진 저장: ${id} (${saved.size} bytes)`);
      } else {
        this.log(`사건 사진을 저장하지 않았습니다: ${id} · ${saved.reason}`);
      }
    }

    const alert = this.dispatcher.buildAlert(id, source, payload);
    this.log(
      `담당자 알림 분배: ${alert.code} → ${alert.targets.join(",")} (장비 제어 없음)`
    );
    this.eventExtras.set(id, { cameraZone: payload.camera_zone ?? null, snapshotUrl });
    try {
      this.dispatcher.dispatch(alert);
    } finally {
      this.eventExtras.delete(id);
    }
  }

  // MARK: - /mobile (iPhone)

  private handleMobileConnection(socket: WebSocket): void {
    const slot: MobileSlot = { socket, source: null, alive: true };
    this.mobileClients.add(slot);
    this.log(`iPhone 소켓 연결 (현재 ${this.mobileClients.size}대)`);

    socket.on("pong", () => {
      slot.alive = true;
    });

    socket.on("message", (data) => {
      slot.alive = true;
      const text = typeof data === "string" ? data : data.toString("utf8");
      this.handleMobileMessage(slot, text);
    });

    socket.on("close", () => {
      this.mobileClients.delete(slot);
      this.log(`iPhone 소켓 종료${slot.source ? `: ${slot.source}` : ""} (현재 ${this.mobileClients.size}대)`);
    });

    socket.on("error", (err) => {
      this.log(`iPhone 소켓 오류: ${err.message}`);
    });
  }

  private handleMobileMessage(slot: MobileSlot, text: string): void {
    const envelope = this.parseEnvelope(text);
    if (!envelope) {
      return;
    }
    slot.source = envelope.source;

    if (envelope.type !== "SPOT_CHECK_REQ") {
      this.log(`/mobile 에서 처리하지 않는 메시지 종류: ${envelope.type}`);
      return;
    }

    const payload: SpotCheckReqPayload = {
      location_hint: asString(envelope.payload.location_hint) ?? "",
      query_text: asString(envelope.payload.query_text) ?? "",
      image_base64: asString(envelope.payload.image_base64) ?? "",
    };
    const requestId = envelope.id;

    if (this.runningSpotChecks >= MAX_CONCURRENT_SPOT_CHECKS) {
      this.log(`스팟 체크가 밀려 바로 지연 응답합니다: ${requestId}`);
      this.sendSpotCheckResult(slot.socket, {
        ref_id: requestId,
        status: "UNCLEAR",
        summary: SPOT_CHECK_FALLBACK_SUMMARY,
        tts_briefing: SPOT_CHECK_FALLBACK_TTS,
      });
      return;
    }

    this.runningSpotChecks += 1;
    this.log(`스팟 체크 요청: ${requestId} 위치=${payload.location_hint || "미지정"}`);

    this.analyzer
      .analyze({ requestId, payload, contextLine: this.showContext.describeForPrompt() })
      .then((outcome) => {
        this.log(
          `스팟 체크 결과: ${requestId} ${outcome.result.status} 경로=${outcome.path} ${outcome.elapsedMs}ms` +
            (outcome.detail ? ` 까닭=${outcome.detail}` : "")
        );
        this.listeners.onSpotCheck?.(outcome);
        this.sendSpotCheckResult(slot.socket, outcome.result);
      })
      .catch((err: unknown) => {
        // analyze 는 예외를 던지지 않지만, 혹시 몰라 한 번 더 막습니다.
        const message = err instanceof Error ? err.message : String(err);
        this.log(`스팟 체크 처리 오류: ${message}`);
        this.sendSpotCheckResult(slot.socket, {
          ref_id: requestId,
          status: "UNCLEAR",
          summary: SPOT_CHECK_FALLBACK_SUMMARY,
          tts_briefing: SPOT_CHECK_FALLBACK_TTS,
        });
      })
      .finally(() => {
        this.runningSpotChecks -= 1;
      });
  }

  private sendSpotCheckResult(socket: WebSocket, payload: SpotCheckResPayload): void {
    this.safeSend(socket, {
      id: this.nextId("spot"),
      type: "SPOT_CHECK_RES",
      source: HUB_SOURCE,
      timestamp: Date.now(),
      payload,
    });
  }

  /**
   * 분배된 알림을 문맥 필터에 통과시킨 뒤 iPhone 들에 방송합니다.
   * 정상 큐로 보이거나 허브에만 기록할 사건이면 생략(정상 큐는 설정에 따라 INFO 로 낮춤)합니다. 파트 앱 알림은 그대로 둡니다.
   */
  private publishMobileAlert(alert: DispatchAlert): void {
    const decision = this.showContext.evaluate(alert);
    if (decision.action === "SUPPRESS") {
      this.log(`모바일 경보 생략: ${alert.code} (${decision.reason})`);
      return;
    }
    if (severityRank(decision.severity) < severityRank(this.options.mobileMinSeverity)) {
      this.log(`모바일 최소 심각도 미만이라 생략: ${alert.code} ${decision.severity}`);
      return;
    }
    if (decision.action === "DOWNGRADE") {
      this.log(`정상 큐로 보고 모바일 경보를 INFO 로 낮춤: ${alert.code}`);
    }

    const extras = this.eventExtras.get(alert.eventId);
    const payload = this.showContext.buildMobileAlert(
      alert,
      decision,
      extras?.cameraZone ?? null,
      extras?.snapshotUrl ?? null
    );

    const envelope = {
      id: this.nextId("malert"),
      type: "MOBILE_ALERT",
      source: HUB_SOURCE,
      timestamp: Date.now(),
      payload,
    };
    let sent = 0;
    for (const slot of this.mobileClients) {
      if (this.safeSend(slot.socket, envelope)) {
        sent += 1;
      }
    }
    this.log(`MOBILE_ALERT ${payload.severity} "${payload.summary}" → iPhone ${sent}대`);
    this.listeners.onMobileAlert?.(payload);
  }

  /** 10초마다 핑을 보내고, 두 번 연속 답이 없으면 끊습니다. */
  private startMobilePing(): void {
    if (this.mobilePingTimer) {
      return;
    }
    this.mobilePingTimer = setInterval(() => {
      for (const slot of this.mobileClients) {
        if (!slot.alive) {
          this.log("iPhone 응답 없음, 연결을 정리합니다");
          slot.socket.terminate();
          this.mobileClients.delete(slot);
          continue;
        }
        slot.alive = false;
        try {
          slot.socket.ping();
        } catch {
          // 닫히는 중인 소켓은 다음 주기에 정리됩니다.
        }
      }
    }, this.options.mobilePingIntervalMs);
    this.mobilePingTimer.unref?.();
  }

  // MARK: - 공통

  /** 겉봉투(id, type, source, timestamp, payload)를 검사합니다. 잘못되면 로그만 남기고 null. */
  private parseEnvelope(text: string): {
    id: string;
    type: SignalType | string;
    source: string;
    timestamp: number;
    payload: Record<string, unknown>;
  } | null {
    let parsed: unknown;
    try {
      parsed = JSON.parse(text);
    } catch {
      this.log("잘못된 JSON 이라 무시합니다");
      return null;
    }
    if (!isRecord(parsed)) {
      this.log("메시지 겉봉투가 객체가 아니라 무시합니다");
      return null;
    }
    const id = asString(parsed.id);
    const type = asString(parsed.type);
    const source = asString(parsed.source);
    const timestamp = asNumber(parsed.timestamp);
    const payload = parsed.payload;
    if (!id || !type || !source || timestamp == null || !isRecord(payload)) {
      this.log("id/type/source/timestamp/payload 가 빠져 무시합니다");
      return null;
    }
    return { id, type, source, timestamp, payload };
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

  private safeSend(socket: WebSocket, envelope: unknown): boolean {
    if (socket.readyState !== WebSocket.OPEN) {
      return false;
    }
    try {
      socket.send(JSON.stringify(envelope));
      return true;
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      this.log(`전송 실패: ${message}`);
      return false;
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

  private readEvent(payload: Record<string, unknown>): ExtendedEventPayload | null {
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

    const result: ExtendedEventPayload = { category, code, severity, confidence, zone, targets, metrics, message };
    const cameraZone = asString(payload.camera_zone);
    if (cameraZone) {
      result.camera_zone = cameraZone;
    }
    if (isRecord(payload.snapshot)) {
      const jpeg = asString(payload.snapshot.jpeg_base64);
      if (jpeg) {
        result.snapshot = {
          jpeg_base64: jpeg,
          width: asNumber(payload.snapshot.width) ?? undefined,
          height: asNumber(payload.snapshot.height) ?? undefined,
        };
      }
    }
    return result;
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

/** 프롬프트 지침 원문을 밖에서 확인할 수 있게 내보냅니다. */
export { SPOT_CHECK_INSTRUCTION };

/** 단독 실행: node dist/server/StageSentinelHub.js */
if (require.main === module) {
  const hub = new StageSentinelHub();
  hub.start().catch((err: NodeJS.ErrnoException) => {
    if (err.code === "EADDRINUSE") {
      console.error(`포트 ${hub.config.port} 를 다른 프로그램이 쓰고 있습니다. SENSOR_HUB_PORT 를 바꿔 주세요. (스마트큐는 8080, 이 허브는 8090 이 기본)`);
    } else {
      console.error(err);
    }
    process.exit(1);
  });
  const shutdown = () => {
    hub.stop().finally(() => process.exit(0));
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
}
