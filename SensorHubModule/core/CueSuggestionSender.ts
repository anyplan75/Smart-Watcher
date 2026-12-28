/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * CueSuggestionSender — 감지 신호를 스마트큐(SmartQ)에 "제안"으로만 보냅니다.
 *
 * 중요: 큐를 진행시키지 않습니다. 부르는 주소는 POST /api/suggestions 하나로 고정돼 있고,
 * 스마트큐에서 사람이 GO 를 눌러야 큐가 넘어갑니다.
 * 스마트큐가 꺼져 있거나 느려도 기다리지 않으므로 허브의 다른 알림은 늦어지지 않습니다.
 */

import { DispatchAlert } from "../types/sensorProtocol";

const SUGGESTION_PATH = "/api/suggestions";

/**
 * 제안으로 보낼 수 있는 사건입니다. 설정으로 줄일 수는 있어도 늘릴 수는 없습니다.
 * 하울링·폭음·비상·센서 끊김은 문제를 알리는 신호라 "다음 큐로" 제안하지 않습니다.
 */
const SUGGESTIBLE_CODES: readonly string[] = [
  "STAGE_BLACKOUT",
  "STAGE_LIGHT_ON",
  "MOTION_ENTER",
  "SONG_END_SILENCE",
  "APPLAUSE_SURGE",
];

/** 스마트큐가 응답하지 않을 때 쌓이지 않게, 동시에 보내는 수를 제한합니다. */
const MAX_IN_FLIGHT = 4;

export type SuggestionOutcome = "accepted" | "ignored" | "failed" | "skipped";

export interface CueSuggestionConfig {
  /** 스마트큐 주소. 예: http://192.168.0.20:8080 */
  baseUrl: string;
  /** 스마트큐에 SMARTQ_HUB_TOKEN 이 있을 때만 필요합니다. 기록하지 않습니다. */
  token?: string;
  /** 보낼 사건 이름. 없으면 보낼 수 있는 사건 전부입니다. */
  codes?: string[];
  timeoutMs?: number;
}

export class CueSuggestionSender {
  private readonly endpoint: string;
  private readonly token: string;
  private readonly codes: Set<string>;
  private readonly timeoutMs: number;
  private inFlight = 0;
  private last: SuggestionOutcome | null = null;

  constructor(
    config: CueSuggestionConfig,
    private readonly log: (line: string) => void = () => undefined
  ) {
    const url = new URL(config.baseUrl);
    if (url.protocol !== "http:" && url.protocol !== "https:") {
      throw new Error("스마트큐 주소는 http:// 또는 https:// 로 시작해야 합니다");
    }
    // 주소 뒤에 다른 경로가 적혀 있어도 버립니다. 실수로 /api/go 를 부르는 일을 막습니다.
    this.endpoint = `${url.origin}${SUGGESTION_PATH}`;
    this.token = config.token ?? "";
    const wanted = config.codes?.length ? config.codes : SUGGESTIBLE_CODES;
    this.codes = new Set(wanted.filter((code) => SUGGESTIBLE_CODES.includes(code)));
    this.timeoutMs = config.timeoutMs ?? 1_500;
  }

  get lastOutcome(): SuggestionOutcome | null {
    return this.last;
  }

  /**
   * 제안을 보냅니다. 절대 예외를 던지지 않습니다.
   * 다시 보내기는 하지 않습니다. 늦게 도착한 제안은 이미 지나간 상황이라 오히려 위험합니다.
   */
  async send(alert: DispatchAlert): Promise<SuggestionOutcome> {
    if (!this.codes.has(alert.code)) {
      return "skipped";
    }
    if (this.inFlight >= MAX_IN_FLIGHT) {
      this.log(`스마트큐 응답이 밀려 제안을 버립니다: ${alert.code}`);
      return this.finish("failed");
    }

    this.inFlight += 1;
    try {
      const headers: Record<string, string> = { "Content-Type": "application/json" };
      if (this.token) {
        headers["x-smartq-token"] = this.token;
      }
      const res = await fetch(this.endpoint, {
        method: "POST",
        headers,
        body: JSON.stringify({
          eventId: alert.eventId,
          code: alert.code,
          message: alert.message,
          zone: alert.zone,
          source: alert.source,
        }),
        // 다른 주소로 넘겨 보내라는 응답은 따르지 않습니다.
        redirect: "error",
        signal: AbortSignal.timeout(this.timeoutMs),
      });
      if (!res.ok) {
        this.log(`스마트큐가 제안을 받지 않았습니다: ${alert.code} (HTTP ${res.status})`);
        await res.body?.cancel();
        return this.finish("failed");
      }
      const body = (await res.json()) as { accepted?: unknown; reason?: unknown };
      if (body.accepted === true) {
        this.log(`스마트큐에 제안 표시: ${alert.code}`);
        return this.finish("accepted");
      }
      this.log(`스마트큐가 제안을 띄우지 않음: ${alert.code} (${String(body.reason ?? "까닭 없음").slice(0, 60)})`);
      return this.finish("ignored");
    } catch (err) {
      const name = err instanceof Error ? err.name : "오류";
      this.log(`스마트큐에 제안을 보내지 못했습니다: ${alert.code} (${name})`);
      return this.finish("failed");
    } finally {
      this.inFlight -= 1;
    }
  }

  private finish(outcome: SuggestionOutcome): SuggestionOutcome {
    this.last = outcome;
    return outcome;
  }
}

/**
 * 환경 변수로 전송기를 만듭니다. SMARTQ_SUGGEST_URL 이 비어 있으면 꺼짐(null)입니다.
 * 주소가 잘못돼도 허브는 그대로 켜지고, 제안만 꺼집니다.
 */
export function createSuggestionSenderFromEnv(
  env: NodeJS.ProcessEnv,
  log: (line: string) => void
): CueSuggestionSender | null {
  const baseUrl = env.SMARTQ_SUGGEST_URL?.trim();
  if (!baseUrl) {
    return null;
  }
  try {
    return new CueSuggestionSender(
      {
        baseUrl,
        token: env.SMARTQ_SUGGEST_TOKEN?.trim(),
        codes: env.SMARTQ_SUGGEST_CODES?.split(",").map((code) => code.trim().toUpperCase()).filter(Boolean),
      },
      log
    );
  } catch {
    log("SMARTQ_SUGGEST_URL 형식이 올바르지 않아 스마트큐 제안을 끕니다");
    return null;
  }
}
