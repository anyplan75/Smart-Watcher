/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * simulateSuggestion — 허브가 스마트큐에 "제안"만 보내는지 확인하는 시험입니다.
 *
 * 가짜 스마트큐를 켜서 정상·느림·꺼짐·오류·다른 주소로 넘기기 상황을 만들고,
 * 어느 때에도 /api/go 를 부르지 않는지, iPad ACK 와 iPhone 경보가 늦어지지 않는지 봅니다.
 */

import http from "http";
import { AddressInfo } from "net";
import { WebSocket } from "ws";
import { createSuggestionSenderFromEnv, CueSuggestionSender } from "../core/CueSuggestionSender";
import { MockVisionAdapter } from "../core/SpotCheckAnalyzer";
import { StageSentinelHub } from "../server/StageSentinelHub";
import { DEFAULT_HUB_CONFIG } from "../types/sensorProtocol";

type Request = { method: string; path: string; token: string | undefined; body: Record<string, unknown> };
type Mode = "ok" | "ignored" | "slow" | "error" | "redirect";
type Envelope = { type: string; payload: Record<string, unknown> };

const HUB_PORT = 18091;
const checks: Array<{ name: string; ok: boolean; detail: string }> = [];
let seq = 0;

function check(name: string, ok: boolean, detail: string): void {
  checks.push({ name, ok, detail });
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function openSocket(path: string): Promise<{ socket: WebSocket; messages: Envelope[] }> {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(`ws://127.0.0.1:${HUB_PORT}${path}`);
    const messages: Envelope[] = [];
    socket.on("message", (data) => messages.push(JSON.parse(data.toString("utf8")) as Envelope));
    socket.once("open", () => resolve({ socket, messages }));
    socket.once("error", reject);
  });
}

async function main(): Promise<void> {
  const requests: Request[] = [];
  let mode: Mode = "ok";
  const smartq = http.createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      requests.push({
        method: req.method ?? "",
        path: req.url ?? "",
        token: req.headers["x-smartq-token"] as string | undefined,
        body: JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}") as Record<string, unknown>,
      });
      if (mode === "slow") {
        return;
      }
      if (mode === "redirect") {
        res.writeHead(307, { Location: "/api/go" });
        res.end();
        return;
      }
      res.writeHead(mode === "error" ? 500 : 200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(mode === "ignored" ? { ok: true, accepted: false, reason: "RECENT_GO" } : { ok: true, accepted: true }));
    });
  });
  await new Promise<void>((resolve) => smartq.listen(0, "127.0.0.1", resolve));
  const smartqPort = (smartq.address() as AddressInfo).port;

  const logs: string[] = [];
  const sender = new CueSuggestionSender(
    // 일부러 /api/go 까지 적은 주소입니다. 뒤쪽 경로는 버려져야 합니다.
    { baseUrl: `http://127.0.0.1:${smartqPort}/api/go`, token: "test-token", timeoutMs: 600 },
    (line) => logs.push(line)
  );
  const hub = new StageSentinelHub(
    { host: "127.0.0.1", port: HUB_PORT },
    { snapshotStorage: "memory", visionAdapter: new MockVisionAdapter({ delayMs: 0 }), suggestionSender: sender }
  );
  hub.setListeners({ onLog: (line) => logs.push(line) });
  await hub.start();
  const ipad = await openSocket("/sensor");
  const phone = await openSocket("/mobile");

  /** 사건 하나를 보내고, iPad ACK 와 iPhone 경보가 돌아오기까지 걸린 시간을 잽니다. */
  const fire = async (code: string, extra: Record<string, unknown> = {}, id = `evt_sg_${(seq += 1)}`) => {
    const started = Date.now();
    ipad.socket.send(
      JSON.stringify({
        id,
        type: "EVENT",
        source: "ipad_test",
        timestamp: started,
        payload: { category: "AUDIO", code, severity: "INFO", confidence: 0.9, zone: "house", targets: ["AUDIO"], metrics: {}, message: `${code} 시험`, ...extra },
      })
    );
    let ackMs = -1;
    let alertMs = -1;
    while (Date.now() - started < 1_000 && (ackMs < 0 || alertMs < 0)) {
      if (ackMs < 0 && ipad.messages.some((m) => m.type === "ACK" && m.payload.ref_id === id)) ackMs = Date.now() - started;
      if (alertMs < 0 && phone.messages.some((m) => m.payload.ref_event_id === id)) alertMs = Date.now() - started;
      await sleep(5);
    }
    return { id, ackMs, alertMs };
  };
  const onTime = (r: { ackMs: number; alertMs: number }) => r.ackMs >= 0 && r.ackMs < 200 && r.alertMs >= 0 && r.alertMs < 200;

  const normal = await fire("SONG_END_SILENCE");
  await sleep(100);
  const first = requests[0];
  check(
    "곡 종료를 제안으로 보냄",
    requests.length === 1 && first?.method === "POST" && first.path === "/api/suggestions" && first.body.eventId === normal.id && first.body.code === "SONG_END_SILENCE",
    `요청 ${requests.length}개 path=${first?.path}`
  );
  check("토큰은 머리글로만 보냄", first?.token === "test-token" && !JSON.stringify(first?.body).includes("test-token"), "x-smartq-token");
  check("기록에 토큰 없음", !logs.join("\n").includes("test-token"), `기록 ${logs.length}줄`);

  await fire("SONG_END_SILENCE", {}, normal.id);
  await sleep(100);
  check("같은 사건 번호는 다시 보내지 않음", requests.length === 1, `요청 ${requests.length}개`);

  await fire("FEEDBACK_DETECTED", { severity: "WARNING" });
  await fire("SUDDEN_NOISE", { severity: "WARNING" });
  await fire("EMERGENCY_BLACKOUT_SILENCE", { severity: "CRITICAL" });
  await fire("SONG_END_SILENCE", { confidence: 0.5 });
  await sleep(100);
  check("문제 신호와 낮은 확신도는 제안하지 않음", requests.length === 1, `요청 ${requests.length}개`);

  await fire("MOTION_EXIT");
  await sleep(100);
  check("MOTION_EXIT 는 제안하지 않음", requests.length === 1, `요청 ${requests.length}개`);

  hub.updateShowContext({ active_mode: "INTERMISSION" });
  await fire("SONG_END_SILENCE");
  await sleep(100);
  check("휴식 시간에는 제안하지 않음", requests.length === 1, `요청 ${requests.length}개`);
  hub.updateShowContext({ active_mode: "LIVE" });

  mode = "ignored";
  await fire("SONG_END_SILENCE");
  await sleep(100);
  check("스마트큐가 띄우지 않은 제안을 구분함", sender.lastOutcome === "ignored", `결과=${sender.lastOutcome}`);

  mode = "slow";
  const slow = await Promise.all(Array.from({ length: 8 }, () => fire("SONG_END_SILENCE")));
  check("스마트큐가 멈춰도 ACK·iPhone 경보는 제때", slow.every(onTime), slow.map((r) => `${r.ackMs}/${r.alertMs}ms`).join(" "));
  await sleep(800);
  check("응답이 없으면 포기함", sender.lastOutcome === "failed", `결과=${sender.lastOutcome}`);

  mode = "error";
  const failed = await fire("SONG_END_SILENCE");
  await sleep(100);
  check("스마트큐 오류 때도 경보는 제때", onTime(failed) && sender.lastOutcome === "failed", `${failed.ackMs}/${failed.alertMs}ms`);

  mode = "redirect";
  await fire("SONG_END_SILENCE");
  await sleep(100);
  check("다른 주소로 넘기는 응답을 따르지 않음", sender.lastOutcome === "failed", `결과=${sender.lastOutcome}`);

  const health = (await (await fetch(`http://127.0.0.1:${HUB_PORT}/health`)).json()) as Record<string, unknown>;
  check("/health 에 제안 상태 표시", JSON.stringify(health.smartq_suggestion) === '{"enabled":true,"last":"failed"}', JSON.stringify(health.smartq_suggestion));

  smartq.closeAllConnections();
  await new Promise<void>((resolve) => smartq.close(() => resolve()));
  const off = await fire("SONG_END_SILENCE");
  await sleep(100);
  check("스마트큐가 꺼져 있어도 경보는 제때", onTime(off) && sender.lastOutcome === "failed", `${off.ackMs}/${off.alertMs}ms`);

  check("어느 때에도 /api/go 를 부르지 않음", requests.every((r) => r.path === "/api/suggestions"), `요청 ${requests.length}개`);

  const none = (): void => undefined;
  check("주소가 없으면 꺼짐", createSuggestionSenderFromEnv({}, none) === null, "SMARTQ_SUGGEST_URL 없음");
  check("잘못된 주소면 꺼짐", createSuggestionSenderFromEnv({ SMARTQ_SUGGEST_URL: "smartq" }, none) === null, "형식 오류");
  const forced = createSuggestionSenderFromEnv({ SMARTQ_SUGGEST_URL: "http://127.0.0.1:9", SMARTQ_SUGGEST_CODES: "EMERGENCY_BLACKOUT_SILENCE" }, none);
  const forcedResult = await forced?.send({
    eventId: "evt_forced", source: "t", category: "SYSTEM", code: "EMERGENCY_BLACKOUT_SILENCE", severity: "CRITICAL",
    zone: "", message: "", metrics: {}, receivedAt: Date.now(), targets: ["ALL"],
  });
  check("설정으로도 비상 신호는 제안할 수 없음", forcedResult === "skipped", `결과=${forcedResult}`);
  const forcedExit = createSuggestionSenderFromEnv({ SMARTQ_SUGGEST_URL: "http://127.0.0.1:9", SMARTQ_SUGGEST_CODES: "MOTION_EXIT" }, none);
  const forcedExitResult = await forcedExit?.send({
    eventId: "evt_exit", source: "t", category: "VISUAL", code: "MOTION_EXIT", severity: "INFO",
    zone: "roi_1", message: "", metrics: {}, receivedAt: Date.now(), targets: ["VIDEO"],
  });
  check("설정으로도 MOTION_EXIT 는 제안할 수 없음", forcedExitResult === "skipped", `결과=${forcedExitResult}`);
  check("기본 포트가 스마트큐(8080)와 다름", DEFAULT_HUB_CONFIG.port === 8090, `port=${DEFAULT_HUB_CONFIG.port}`);

  ipad.socket.close();
  phone.socket.close();
  await hub.stop();

  const bad = checks.filter((c) => !c.ok);
  console.log("=== SensorHub simulateSuggestion 시험 결과 ===");
  for (const c of checks) {
    console.log(`${c.ok ? "PASS" : "FAIL"}  ${c.name}  |  ${c.detail}`);
  }
  console.log(`합계: ${checks.length - bad.length}/${checks.length} 통과`);
  if (bad.length > 0) {
    process.exitCode = 1;
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
