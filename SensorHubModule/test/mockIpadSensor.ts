/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * mockIpadSensor — 실제 iPad 없이 허브를 검증합니다.
 *
 * 순서:
 * 1) 5초 주기 HEARTBEAT 로 생존 신호를 확인합니다.
 * 2) 되울림(FEEDBACK_DETECTED) 사건을 보내고 ACK·알림을 확인합니다.
 * 3) 암전(STAGE_BLACKOUT) 사건을 보내고 ACK·알림을 확인합니다.
 * 4) 연결을 끊고 15초 뒤 OFFLINE 과 "현장 감시 센서 연결 끊김" 을 확인합니다.
 *
 * 알림은 담당자 확인용이며, 이 시험도 파트 장비를 제어하지 않습니다.
 */

import { WebSocket } from "ws";
import { StageSentinelHub } from "../server/StageSentinelHub";
import { DispatchAlert, OFFLINE_MESSAGE } from "../types/sensorProtocol";

const SOURCE = "ipad_pro3_stage_cam";
const TEST_PORT = 18080;
const HUB_URL = `ws://127.0.0.1:${TEST_PORT}/sensor`;

type Check = { name: string; ok: boolean; detail: string };

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function envelope(
  type: string,
  payload: Record<string, unknown>,
  id?: string
): string {
  return JSON.stringify({
    id: id ?? `evt_${Date.now()}_${Math.floor(Math.random() * 90 + 10)}`,
    type,
    source: SOURCE,
    timestamp: Date.now(),
    payload,
  });
}

function heartbeatPayload(): Record<string, unknown> {
  return {
    status: "ACTIVE",
    battery_pct: 88,
    is_charging: true,
    thermal_state: "NOMINAL",
    fps: 8,
  };
}

async function main(): Promise<void> {
  const checks: Check[] = [];
  const alerts: DispatchAlert[] = [];
  const acks: Array<{ ref_id: string; accepted: boolean }> = [];
  const logs: string[] = [];

  const hub = new StageSentinelHub({
    host: "127.0.0.1",
    port: TEST_PORT,
    path: "/sensor",
    offlineAfterMs: 15_000,
    watchdogIntervalMs: 500,
  }, { suggestionSender: null });

  hub.setListeners({
    onAlert: (alert) => {
      alerts.push(alert);
    },
    onLog: (line) => {
      logs.push(line);
    },
  });

  await hub.start();

  const socket = new WebSocket(HUB_URL);
  await new Promise<void>((resolve, reject) => {
    socket.once("open", () => resolve());
    socket.once("error", reject);
  });

  socket.on("message", (data) => {
    try {
      const parsed = JSON.parse(data.toString("utf8"));
      if (parsed?.type === "ACK" && parsed?.payload) {
        acks.push({
          ref_id: String(parsed.payload.ref_id),
          accepted: Boolean(parsed.payload.accepted),
        });
      }
    } catch {
      // 시험 중 잘못된 수신은 무시합니다.
    }
  });

  // 1) 생존 신호: 바로 한 번, 5초 뒤 한 번 더 보냅니다.
  socket.send(envelope("HEARTBEAT", heartbeatPayload(), `hb_${Date.now()}_01`));
  await sleep(400);

  const afterFirst = hub.registry.get(SOURCE);
  // 레지스트리는 같은 객체를 계속 고치므로, 첫 하트비트 시각은 숫자로 따로 기억합니다.
  const firstHeartbeatAt = afterFirst?.lastHeartbeatAt ?? 0;
  checks.push({
    name: "생존 신호 1회 수신",
    ok: Boolean(
      afterFirst &&
        afterFirst.linkState === "ONLINE" &&
        afterFirst.batteryPct === 88 &&
        afterFirst.isCharging === true &&
        afterFirst.fps === 8
    ),
    detail: afterFirst
      ? `link=${afterFirst.linkState} battery=${afterFirst.batteryPct} fps=${afterFirst.fps}`
      : "센서 상태 없음",
  });

  await sleep(5_000);
  socket.send(envelope("HEARTBEAT", heartbeatPayload(), `hb_${Date.now()}_02`));
  await sleep(400);

  const afterSecond = hub.registry.get(SOURCE);
  const heartbeatGap = afterSecond
    ? afterSecond.lastHeartbeatAt - firstHeartbeatAt
    : 0;
  checks.push({
    name: "생존 신호 5초 주기 갱신",
    ok: Boolean(
      afterSecond &&
        afterSecond.linkState === "ONLINE" &&
        heartbeatGap >= 4_500
    ),
    detail: `heartbeatGapMs=${heartbeatGap} link=${afterSecond?.linkState}`,
  });

  // 2) 되울림
  const feedbackId = `evt_${Date.now()}_11`;
  socket.send(
    envelope(
      "EVENT",
      {
        category: "AUDIO",
        code: "FEEDBACK_DETECTED",
        severity: "WARNING",
        confidence: 0.91,
        zone: "stage",
        targets: ["AUDIO"],
        metrics: { peak_freq_hz: 2480, peak_excess_db: 17.2 },
        message: "하울링처럼 좁은 주파수 소리가 계속 커지고 있습니다.",
      },
      feedbackId
    )
  );
  await sleep(400);

  const feedbackAck = acks.find((item) => item.ref_id === feedbackId);
  const feedbackAlert = alerts.find((item) => item.eventId === feedbackId);
  checks.push({
    name: "되울림 ACK",
    ok: Boolean(feedbackAck?.accepted),
    detail: feedbackAck
      ? `ref_id=${feedbackAck.ref_id} accepted=${feedbackAck.accepted}`
      : "ACK 없음",
  });
  checks.push({
    name: "되울림 담당자 알림(AUDIO)",
    ok: Boolean(
      feedbackAlert &&
        feedbackAlert.code === "FEEDBACK_DETECTED" &&
        feedbackAlert.targets.includes("AUDIO") &&
        !feedbackAlert.targets.includes("LIGHTING")
    ),
    detail: feedbackAlert
      ? `targets=${feedbackAlert.targets.join(",")} severity=${feedbackAlert.severity}`
      : "알림 없음",
  });

  // 3) 암전
  const blackoutId = `evt_${Date.now()}_12`;
  socket.send(
    envelope(
      "EVENT",
      {
        category: "VISUAL",
        code: "STAGE_BLACKOUT",
        severity: "WARNING",
        confidence: 0.88,
        zone: "stage",
        targets: ["LIGHTING", "VIDEO"],
        metrics: { luma: 12, prev_luma: 90 },
        message: "무대가 갑자기 어두워졌습니다.",
      },
      blackoutId
    )
  );
  await sleep(400);

  const blackoutAck = acks.find((item) => item.ref_id === blackoutId);
  const blackoutAlert = alerts.find((item) => item.eventId === blackoutId);
  checks.push({
    name: "암전 ACK",
    ok: Boolean(blackoutAck?.accepted),
    detail: blackoutAck
      ? `ref_id=${blackoutAck.ref_id} accepted=${blackoutAck.accepted}`
      : "ACK 없음",
  });
  checks.push({
    name: "암전 담당자 알림(LIGHTING, VIDEO)",
    ok: Boolean(
      blackoutAlert &&
        blackoutAlert.code === "STAGE_BLACKOUT" &&
        blackoutAlert.targets.includes("LIGHTING") &&
        blackoutAlert.targets.includes("VIDEO")
    ),
    detail: blackoutAlert
      ? `targets=${blackoutAlert.targets.join(",")}`
      : "알림 없음",
  });

  // 잘못된 JSON 이 서버를 죽이지 않는지 확인합니다.
  socket.send("{not-json");
  await sleep(200);
  const stillOnline = hub.registry.get(SOURCE)?.linkState === "ONLINE";
  checks.push({
    name: "잘못된 JSON 이후에도 서버 유지",
    ok: stillOnline && socket.readyState === WebSocket.OPEN,
    detail: `link=${hub.registry.get(SOURCE)?.linkState} socket=${socket.readyState}`,
  });

  // 4) 연결 끊김: 소켓을 닫고 15초 이상 기다립니다.
  socket.close();
  const closedAt = Date.now();
  await sleep(15_600);

  const afterOffline = hub.registry.get(SOURCE);
  const offlineAlert = alerts.find(
    (item) => item.code === "SENSOR_OFFLINE" && item.source === SOURCE
  );
  const waited = Date.now() - closedAt;
  checks.push({
    name: "연결 끊김 15초 후 OFFLINE",
    ok: afterOffline?.linkState === "OFFLINE" && waited >= 15_000,
    detail: `link=${afterOffline?.linkState} waitedMs=${waited}`,
  });
  checks.push({
    name: "연결 끊김 CRITICAL 알림",
    ok: Boolean(
      offlineAlert &&
        offlineAlert.severity === "CRITICAL" &&
        offlineAlert.message === OFFLINE_MESSAGE &&
        offlineAlert.targets.includes("INTERCOM") &&
        offlineAlert.targets.includes("ALL")
    ),
    detail: offlineAlert
      ? `message=${offlineAlert.message} targets=${offlineAlert.targets.join(",")}`
      : "오프라인 알림 없음",
  });

  await hub.stop();

  const failed = checks.filter((item) => !item.ok);
  console.log("=== SensorHub mockIpadSensor 시험 결과 ===");
  for (const item of checks) {
    console.log(`${item.ok ? "PASS" : "FAIL"}  ${item.name}  |  ${item.detail}`);
  }
  console.log(`합계: ${checks.length - failed.length}/${checks.length} 통과`);
  if (failed.length > 0) {
    console.log("실패 항목이 있습니다.");
    process.exitCode = 1;
  } else {
    console.log("모든 항목 통과. 알림은 담당자 확인용이며 파트 장비를 제어하지 않았습니다.");
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
