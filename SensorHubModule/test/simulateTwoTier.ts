/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * simulateTwoTier — 실제 iPad·iPhone 없이 2단 계층 전체 흐름을 검증합니다.
 *
 * 순서:
 * 1) 가상 iPhone 이 /mobile 에 붙고, 가상 iPad 가 /sensor 에 생존 신호를 보냅니다.
 * 2) 공연 문맥(큐 12, 조명 NORMAL)을 POST /context 로 넣습니다.
 * 3) iPad 가 스냅샷 포함 암전 EVENT → ACK → 문맥 필터 → iPhone MOBILE_ALERT 수신 → 사진 GET
 * 4) iPhone SPOT_CHECK_REQ → SPOT_CHECK_RES (모의 AI)
 * 5) 문맥상 정상 큐(조명 이미 BLACKOUT) → 모바일 경보 생략, 파트 알림은 유지
 * 6) CRITICAL 과 암전·침묵 동시(WARNING)는 정상 큐 문맥에서도 생략하지 않음
 * 7) AI 8초 타임아웃 경로 → "분석 지연, 육안 확인 필요", 서버 계속 동작
 * 8) AI 오류 경로, 사진 없음, 잘못된 JSON, 사진 주소 공격 차단
 * 9) SnapshotStore 200장·2시간 자동 정리, DOWNGRADE 설정, 키 없을 때 모의 어댑터
 *
 * 알림은 담당자 확인용이며 이 시험도 파트 장비를 제어하지 않습니다.
 */

import fs from "fs";
import os from "os";
import path from "path";
import { WebSocket } from "ws";
import { ShowContextManager } from "../core/ShowContextManager";
import { SnapshotStore } from "../core/SnapshotStore";
import {
  createVisionAdapterFromEnv,
  MockVisionAdapter,
  SPOT_CHECK_INSTRUCTION,
} from "../core/SpotCheckAnalyzer";
import { StageSentinelHub } from "../server/StageSentinelHub";
import {
  charLength,
  MobileAlertPayload,
  SPOT_CHECK_FALLBACK_SUMMARY,
  SpotCheckResPayload,
  SUMMARY_MAX_CHARS,
  TTS_MAX_CHARS,
} from "../types/extendedProtocol";
import { DispatchAlert } from "../types/sensorProtocol";

const IPAD = "ipad_pro3_stage_cam";
const IPHONE = "iphone_stage_eye_01";
const PORT = 18081;
const BASE_HTTP = `http://127.0.0.1:${PORT}`;
const BASE_WS = `ws://127.0.0.1:${PORT}`;

type Check = { name: string; ok: boolean; detail: string };
type Envelope = { id: string; type: string; source: string; timestamp: number; payload: Record<string, unknown> };

const checks: Check[] = [];
function check(name: string, ok: boolean, detail: string): void {
  checks.push({ name, ok, detail });
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

let seq = 0;
function makeId(prefix: string): string {
  seq += 1;
  return `${prefix}_${Date.now()}_${String(seq).padStart(2, "0")}`;
}

function envelope(type: string, source: string, payload: Record<string, unknown>, id = makeId("evt")): string {
  return JSON.stringify({ id, type, source, timestamp: Date.now(), payload });
}

/** 시험용 JPEG 바이트. 머리(FF D8)와 꼬리(FF D9)를 갖춘 작은 덩어리입니다. */
function fakeJpeg(size = 512): Buffer {
  const body = Buffer.alloc(size, 0x37);
  return Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), body, Buffer.from([0xff, 0xd9])]);
}

/** 소켓으로 들어온 메시지를 모아 두고, 조건에 맞는 메시지를 기다립니다. */
class Inbox {
  readonly messages: Envelope[] = [];
  constructor(socket: WebSocket) {
    socket.on("message", (data) => {
      try {
        this.messages.push(JSON.parse(data.toString("utf8")));
      } catch {
        // 시험 중 잘못된 수신은 무시합니다.
      }
    });
  }

  async waitFor(match: (m: Envelope) => boolean, timeoutMs: number): Promise<Envelope | null> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const found = this.messages.find(match);
      if (found) {
        return found;
      }
      await sleep(25);
    }
    return null;
  }
}

function openSocket(url: string): Promise<WebSocket> {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(url);
    socket.once("open", () => resolve(socket));
    socket.once("error", reject);
  });
}

async function postContext(body: unknown): Promise<{ status: number; json: Record<string, unknown> }> {
  const res = await fetch(`${BASE_HTTP}/context`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  return { status: res.status, json: (await res.json()) as Record<string, unknown> };
}

function blackoutEvent(withSnapshot: boolean, overrides: Record<string, unknown> = {}): Record<string, unknown> {
  const payload: Record<string, unknown> = {
    category: "VISUAL",
    code: "STAGE_BLACKOUT",
    severity: "WARNING",
    confidence: 0.9,
    zone: "stage",
    camera_zone: "무대 중앙",
    targets: ["LIGHTING", "VIDEO"],
    metrics: { luma: 11, prev_luma: 92 },
    message: "무대가 갑자기 어두워졌습니다.",
    ...overrides,
  };
  if (withSnapshot) {
    payload.snapshot = { jpeg_base64: fakeJpeg().toString("base64"), width: 352, height: 288 };
  }
  return payload;
}

async function main(): Promise<void> {
  const snapshotDir = fs.mkdtempSync(path.join(os.tmpdir(), "sensorhub-snap-"));
  const fastAdapter = new MockVisionAdapter({ delayMs: 50 });
  const partAlerts: DispatchAlert[] = [];
  const mobileAlerts: MobileAlertPayload[] = [];
  const logs: string[] = [];

  const hub = new StageSentinelHub(
    { host: "127.0.0.1", port: PORT, offlineAfterMs: 15_000, watchdogIntervalMs: 500 },
    {
      snapshotStorage: "disk",
      snapshotDir,
      spotCheckTimeoutMs: 8_000,
      visionAdapter: fastAdapter,
      suggestionSender: null,
    }
  );
  hub.setListeners({
    onAlert: (alert) => partAlerts.push(alert),
    onMobileAlert: (payload) => mobileAlerts.push(payload),
    onLog: (line) => logs.push(line),
  });
  await hub.start();

  // 1) 가상 iPhone, 가상 iPad 연결
  const phone = await openSocket(`${BASE_WS}/mobile`);
  const phoneInbox = new Inbox(phone);
  const ipad = await openSocket(`${BASE_WS}/sensor`);
  const ipadInbox = new Inbox(ipad);
  await sleep(150);
  check("iPhone /mobile 등록", hub.mobileClientCount === 1, `mobileClients=${hub.mobileClientCount}`);

  ipad.send(
    envelope("HEARTBEAT", IPAD, { status: "ACTIVE", battery_pct: 90, is_charging: true, thermal_state: "NOMINAL", fps: 8 }, makeId("hb"))
  );
  await sleep(200);
  check("iPad 생존 신호", hub.registry.get(IPAD)?.linkState === "ONLINE", `link=${hub.registry.get(IPAD)?.linkState}`);

  // 2) 공연 문맥
  const ctxRes = await postContext({ cue_number: "12", lighting_state: "NORMAL", audio_state: "PLAYING", active_mode: "LIVE" });
  check("POST /context 갱신", ctxRes.status === 200 && ctxRes.json.ok === true, `status=${ctxRes.status}`);
  const badCtx = await postContext({ active_mode: "PARTY" });
  check("잘못된 문맥 값 거절", badCtx.status === 400, `status=${badCtx.status} reason=${String(badCtx.json.reason)}`);

  // 3) 스냅샷 포함 암전 → MOBILE_ALERT
  const blackoutId = makeId("evt");
  ipad.send(envelope("EVENT", IPAD, blackoutEvent(true), blackoutId));
  const ack = await ipadInbox.waitFor((m) => m.type === "ACK" && m.payload.ref_id === blackoutId, 2_000);
  check("암전 ACK", Boolean(ack && ack.payload.accepted === true && ack.source === "central_controller"), ack ? "accepted=true" : "ACK 없음");

  const alertMsg = await phoneInbox.waitFor((m) => m.type === "MOBILE_ALERT" && m.payload.ref_event_id === blackoutId, 2_000);
  const alert = alertMsg?.payload as unknown as MobileAlertPayload | undefined;
  check(
    "iPhone MOBILE_ALERT 수신",
    Boolean(alert && alert.severity === "WARNING" && alertMsg?.source === "central_controller"),
    alert ? `severity=${alert.severity} summary="${alert.summary}"` : "MOBILE_ALERT 없음"
  );
  check(
    "MOBILE_ALERT 문맥 결합",
    Boolean(
      alert &&
        alert.context.cue_number === "12" &&
        alert.context.lighting_state === "NORMAL" &&
        alert.context.audio_state === "PLAYING" &&
        alert.context.camera_zone === "무대 중앙" &&
        alert.summary.includes("큐 12")
    ),
    alert ? JSON.stringify(alert.context) : "-"
  );
  check(
    "요약 20자·음성 10초(60자) 이내",
    Boolean(alert && charLength(alert.summary) <= SUMMARY_MAX_CHARS && charLength(alert.tts_briefing) <= TTS_MAX_CHARS && alert.tts_briefing.length > 0),
    alert ? `summary=${charLength(alert.summary)}자 tts=${charLength(alert.tts_briefing)}자 "${alert.tts_briefing}"` : "-"
  );
  check(
    "파트 알림은 그대로 분배",
    partAlerts.some((a) => a.eventId === blackoutId && a.targets.includes("LIGHTING")),
    `partAlerts=${partAlerts.length}`
  );

  const snapshotUrl = alert?.snapshot_url ?? "";
  check("snapshot_url 형식", snapshotUrl === `/snapshots/${blackoutId}.jpg`, `snapshot_url=${snapshotUrl}`);
  const diskFile = path.join(snapshotDir, `${blackoutId}.jpg`);
  check("스냅샷 디스크 저장", fs.existsSync(diskFile), diskFile);

  const imgRes = await fetch(`${BASE_HTTP}${snapshotUrl}`);
  const imgBytes = Buffer.from(await imgRes.arrayBuffer());
  check(
    "GET 스냅샷 JPEG 반환",
    imgRes.status === 200 && imgRes.headers.get("content-type") === "image/jpeg" && imgBytes.equals(fakeJpeg()),
    `status=${imgRes.status} type=${imgRes.headers.get("content-type")} bytes=${imgBytes.length}`
  );
  const missing = await fetch(`${BASE_HTTP}/snapshots/evt_none_99.jpg`);
  const traversal = await fetch(`${BASE_HTTP}/snapshots/..%2F..%2Fetc%2Fpasswd.jpg`);
  check("없는 사진 404 · 경로 공격 400", missing.status === 404 && traversal.status === 400, `missing=${missing.status} traversal=${traversal.status}`);
  const health = await fetch(`${BASE_HTTP}/health`);
  const healthJson = (await health.json()) as Record<string, unknown>;
  const unknownPath = await fetch(`${BASE_HTTP}/admin`);
  check(
    "GET /health · 없는 주소 404",
    health.status === 200 && healthJson.mobile_clients === 1 && healthJson.vision_adapter === "mock" && unknownPath.status === 404,
    `health=${health.status} adapter=${String(healthJson.vision_adapter)} unknown=${unknownPath.status}`
  );

  // 4) 스팟 체크 정상 경로
  const spotId = makeId("spot");
  const spotStart = Date.now();
  phone.send(
    envelope(
      "SPOT_CHECK_REQ",
      IPHONE,
      { location_hint: "앰프랙", query_text: "현재 상태와 이상 여부 확인", image_base64: fakeJpeg(2048).toString("base64") },
      spotId
    )
  );
  const spotRes = await phoneInbox.waitFor((m) => m.type === "SPOT_CHECK_RES" && m.payload.ref_id === spotId, 3_000);
  const spot = spotRes?.payload as unknown as SpotCheckResPayload | undefined;
  check(
    "SPOT_CHECK_RES 수신 (모의 AI)",
    Boolean(spot && ["NORMAL", "ISSUE_FOUND", "UNCLEAR"].includes(spot.status) && spot.status === "NORMAL" && charLength(spot.summary) <= SUMMARY_MAX_CHARS && spot.tts_briefing.length > 0),
    spot ? `status=${spot.status} summary="${spot.summary}" ${Date.now() - spotStart}ms` : "응답 없음"
  );
  const prompt = fastAdapter.lastPrompt ?? "";
  check(
    "AI 프롬프트에 지침 원문·문맥·위치 포함",
    prompt.includes(SPOT_CHECK_INSTRUCTION) && prompt.includes("큐 번호=12") && prompt.includes("앰프랙"),
    `promptChars=${prompt.length}`
  );

  const issueId = makeId("spot");
  phone.send(
    envelope("SPOT_CHECK_REQ", IPHONE, { location_hint: "앰프랙", query_text: "앰프 뒤에 연기가 나는지", image_base64: fakeJpeg().toString("base64") }, issueId)
  );
  const issueRes = await phoneInbox.waitFor((m) => m.type === "SPOT_CHECK_RES" && m.payload.ref_id === issueId, 3_000);
  check("이상 의심 질의 → ISSUE_FOUND", Boolean(issueRes && issueRes.payload.status === "ISSUE_FOUND"), issueRes ? `status=${String(issueRes.payload.status)}` : "응답 없음");

  // 5) 문맥상 정상 큐: 조명이 이미 BLACKOUT
  await postContext({ cue_number: "13", lighting_state: "BLACKOUT" });
  const normalCueId = makeId("evt");
  const partCountBefore = partAlerts.length;
  ipad.send(envelope("EVENT", IPAD, blackoutEvent(false), normalCueId));
  const normalAck = await ipadInbox.waitFor((m) => m.type === "ACK" && m.payload.ref_id === normalCueId, 2_000);
  await sleep(500);
  const leaked = phoneInbox.messages.some((m) => m.type === "MOBILE_ALERT" && m.payload.ref_event_id === normalCueId);
  check(
    "정상 큐 암전 → 모바일 경보 생략",
    Boolean(normalAck) && !leaked && logs.some((l) => l.includes("모바일 경보 생략: STAGE_BLACKOUT") && l.includes("정상 큐 진행으로 봅니다")),
    `ack=${Boolean(normalAck)} mobileLeak=${leaked}`
  );
  check("정상 큐여도 파트 알림은 유지", partAlerts.length === partCountBefore + 1, `partAlerts ${partCountBefore}→${partAlerts.length}`);

  // 움직임 사라짐은 허브에만 기록합니다. 같은 구역의 움직임 감지는 그대로 iPhone 에 갑니다.
  const motionEvent = (code: string) => ({
    ...blackoutEvent(false), code, severity: "INFO", confidence: 0.9, zone: "roi_1", targets: ["VIDEO", "LIGHTING"],
  });
  const exitId = makeId("evt");
  const enterId = makeId("evt");
  ipad.send(envelope("EVENT", IPAD, motionEvent("MOTION_EXIT"), exitId));
  ipad.send(envelope("EVENT", IPAD, motionEvent("MOTION_ENTER"), enterId));
  const exitAck = await ipadInbox.waitFor((m) => m.type === "ACK" && m.payload.ref_id === exitId, 2_000);
  const enterAlert = await phoneInbox.waitFor((m) => m.type === "MOBILE_ALERT" && m.payload.ref_event_id === enterId, 2_000);
  await sleep(300);
  const exitLeaked = phoneInbox.messages.some((m) => m.type === "MOBILE_ALERT" && m.payload.ref_event_id === exitId);
  check(
    "MOTION_EXIT 는 허브에만 기록, iPhone 에는 안 보냄",
    Boolean(exitAck) && !exitLeaked && partAlerts.some((a) => a.eventId === exitId) &&
      logs.some((l) => l.includes("모바일 경보 생략: MOTION_EXIT")),
    `ack=${Boolean(exitAck)} mobileLeak=${exitLeaked}`
  );
  check("MOTION_ENTER 는 그대로 iPhone 에 보냄", Boolean(enterAlert), `수신=${Boolean(enterAlert)}`);

  // 6) CRITICAL 은 생략하지 않음
  const criticalId = makeId("evt");
  ipad.send(envelope("EVENT", IPAD, blackoutEvent(false, { severity: "CRITICAL" }), criticalId));
  const critical = await phoneInbox.waitFor((m) => m.type === "MOBILE_ALERT" && m.payload.ref_event_id === criticalId, 2_000);
  const criticalPart = partAlerts.find((a) => a.eventId === criticalId);
  check(
    "CRITICAL 은 정상 큐 문맥에서도 그대로 전달",
    Boolean(critical && critical.payload.severity === "CRITICAL" && critical.payload.snapshot_url === null && criticalPart?.targets.join() === "ALL"),
    critical ? `severity=${String(critical.payload.severity)} targets=${criticalPart?.targets.join()}` : "전달 안 됨"
  );

  // 업데이트하지 않은 iPad 앱처럼 CRITICAL 로, 대상도 좁게 보내 봅니다.
  const emergencyId = makeId("evt");
  ipad.send(
    envelope(
      "EVENT",
      IPAD,
      blackoutEvent(false, { code: "EMERGENCY_BLACKOUT_SILENCE", severity: "CRITICAL", category: "SYSTEM", targets: ["LIGHTING"] }),
      emergencyId
    )
  );
  const emergency = await phoneInbox.waitFor((m) => m.type === "MOBILE_ALERT" && m.payload.ref_event_id === emergencyId, 2_000);
  const emergencyPart = partAlerts.find((a) => a.eventId === emergencyId);
  check(
    "암전·침묵 동시 → WARNING 으로 낮추고 ALL 에 전달",
    Boolean(
      emergency &&
        emergency.payload.severity === "WARNING" &&
        String(emergency.payload.tts_briefing).startsWith("주의.") &&
        emergencyPart?.severity === "WARNING" &&
        emergencyPart.targets.join() === "ALL"
    ),
    emergency ? `severity=${String(emergency.payload.severity)} targets=${emergencyPart?.targets.join()} summary="${String(emergency.payload.summary)}"` : "전달 안 됨"
  );

  // 7) AI 8초 타임아웃 경로
  hub.analyzer.setAdapter(new MockVisionAdapter({ delayMs: 12_000 }));
  const slowId = makeId("spot");
  const slowStart = Date.now();
  phone.send(
    envelope("SPOT_CHECK_REQ", IPHONE, { location_hint: "조명 트러스", query_text: "", image_base64: fakeJpeg().toString("base64") }, slowId)
  );
  // 기다리는 동안에도 서버가 다른 일을 처리하는지 확인합니다.
  await sleep(1_000);
  ipad.send(
    envelope("HEARTBEAT", IPAD, { status: "ACTIVE", battery_pct: 89, is_charging: true, thermal_state: "NOMINAL", fps: 8 }, makeId("hb"))
  );
  await sleep(200);
  const busyOk = hub.registry.get(IPAD)?.batteryPct === 89;
  const slowRes = await phoneInbox.waitFor((m) => m.type === "SPOT_CHECK_RES" && m.payload.ref_id === slowId, 10_000);
  const slowElapsed = Date.now() - slowStart;
  check(
    "AI 8초 타임아웃 → 분석 지연 응답",
    Boolean(
      slowRes &&
        slowRes.payload.status === "UNCLEAR" &&
        slowRes.payload.summary === SPOT_CHECK_FALLBACK_SUMMARY &&
        slowElapsed >= 7_900 &&
        slowElapsed < 9_500
    ),
    slowRes ? `elapsedMs=${slowElapsed} summary="${String(slowRes.payload.summary)}"` : `응답 없음 elapsedMs=${slowElapsed}`
  );
  check("AI 대기 중에도 서버 동작", busyOk, `battery=${hub.registry.get(IPAD)?.batteryPct}`);

  // 8) AI 오류, 사진 없음, 잘못된 JSON
  hub.analyzer.setAdapter(new MockVisionAdapter({ fail: true }));
  const failId = makeId("spot");
  phone.send(envelope("SPOT_CHECK_REQ", IPHONE, { location_hint: "객석", query_text: "확인", image_base64: fakeJpeg().toString("base64") }, failId));
  const failRes = await phoneInbox.waitFor((m) => m.type === "SPOT_CHECK_RES" && m.payload.ref_id === failId, 3_000);
  check(
    "AI 오류 → 분석 지연 응답",
    Boolean(failRes && failRes.payload.status === "UNCLEAR" && failRes.payload.summary === SPOT_CHECK_FALLBACK_SUMMARY),
    failRes ? `summary="${String(failRes.payload.summary)}"` : "응답 없음"
  );

  hub.analyzer.setAdapter(new MockVisionAdapter({ fixedResponse: "그냥 글자입니다" }));
  const garbleId = makeId("spot");
  phone.send(envelope("SPOT_CHECK_REQ", IPHONE, { location_hint: "객석", query_text: "확인", image_base64: fakeJpeg().toString("base64") }, garbleId));
  const garbleRes = await phoneInbox.waitFor((m) => m.type === "SPOT_CHECK_RES" && m.payload.ref_id === garbleId, 3_000);
  check("AI 형식 오류 → 분석 지연 응답", Boolean(garbleRes && garbleRes.payload.status === "UNCLEAR"), garbleRes ? "UNCLEAR" : "응답 없음");

  hub.analyzer.setAdapter(fastAdapter);
  const noImgId = makeId("spot");
  phone.send(envelope("SPOT_CHECK_REQ", IPHONE, { location_hint: "객석", query_text: "확인", image_base64: "" }, noImgId));
  const noImgRes = await phoneInbox.waitFor((m) => m.type === "SPOT_CHECK_RES" && m.payload.ref_id === noImgId, 2_000);
  check("사진 없는 요청 → UNCLEAR", Boolean(noImgRes && noImgRes.payload.status === "UNCLEAR"), noImgRes ? `summary="${String(noImgRes.payload.summary)}"` : "응답 없음");

  phone.send("{not-json");
  ipad.send("{not-json");
  await sleep(200);
  check(
    "잘못된 JSON 이후에도 /mobile·/sensor 유지",
    phone.readyState === WebSocket.OPEN && ipad.readyState === WebSocket.OPEN && hub.mobileClientCount === 1,
    `phone=${phone.readyState} ipad=${ipad.readyState}`
  );

  // 9) 단위 검증: 사진 정리, DOWNGRADE, 키 없을 때 모의 어댑터
  const store = new SnapshotStore({ snapshotStorage: "memory", snapshotMaxCount: 200, snapshotMaxAgeMs: 2 * 60 * 60 * 1000 });
  const b64 = fakeJpeg(64).toString("base64");
  for (let i = 0; i < 205; i += 1) {
    store.saveBase64(`evt_unit_${i}`, b64);
  }
  check("스냅샷 200장 초과분 삭제", store.count === 200 && !store.has("evt_unit_0") && store.has("evt_unit_204"), `count=${store.count}`);
  const now = Date.now();
  store.saveBase64("evt_old", b64, now - 2 * 60 * 60 * 1000 - 1_000);
  store.prune(now);
  check("스냅샷 2시간 지난 것 삭제", !store.has("evt_old"), `hasOld=${store.has("evt_old")}`);
  const notJpeg = store.saveBase64("evt_png", Buffer.from("not a jpeg").toString("base64"));
  check("JPEG 아닌 사진 거절", notJpeg.ok === false, notJpeg.ok ? "저장됨" : notJpeg.reason);

  const downgrade = new ShowContextManager("DOWNGRADE", { lighting_state: "BLACKOUT" });
  const fakeAlert: DispatchAlert = {
    eventId: "evt_unit_dg",
    source: IPAD,
    category: "VISUAL",
    code: "STAGE_BLACKOUT",
    severity: "WARNING",
    zone: "stage",
    message: "",
    metrics: {},
    receivedAt: Date.now(),
    targets: ["LIGHTING"],
  };
  const dg = downgrade.evaluate(fakeAlert);
  check("DOWNGRADE 설정 시 INFO 로 낮춤", dg.action === "DOWNGRADE" && dg.severity === "INFO", `action=${dg.action} severity=${dg.severity}`);

  const exitDowngrade = downgrade.evaluate({ ...fakeAlert, code: "MOTION_EXIT", severity: "INFO" });
  check("DOWNGRADE 설정이어도 MOTION_EXIT 는 보내지 않음", exitDowngrade.action === "SUPPRESS", `action=${exitDowngrade.action}`);

  const noKey = createVisionAdapterFromEnv({});
  const geminiKeyed = createVisionAdapterFromEnv({ VISION_PROVIDER: "gemini", GEMINI_API_KEY: "dummy-for-test" });
  check("키 없으면 모의 어댑터", noKey.name === "mock" && geminiKeyed.name === "gemini", `noKey=${noKey.name} withKey=${geminiKeyed.name}`);

  phone.close();
  ipad.close();
  await sleep(100);
  await hub.stop();
  const leftover = fs.existsSync(snapshotDir) ? fs.readdirSync(snapshotDir).length : 0;
  fs.rmSync(snapshotDir, { recursive: true, force: true });
  check("허브 종료 시 임시 사진 정리", leftover === 0, `leftoverFiles=${leftover}`);

  const failed = checks.filter((c) => !c.ok);
  console.log("=== SensorHub simulateTwoTier 시험 결과 ===");
  for (const c of checks) {
    console.log(`${c.ok ? "PASS" : "FAIL"}  ${c.name}  |  ${c.detail}`);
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
