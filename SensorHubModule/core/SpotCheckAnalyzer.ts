/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * SpotCheckAnalyzer — iPhone 이 찍어 보낸 사진·질의·현재 공연 문맥을 묶어 비전 AI 에 물어봅니다.
 *
 * - AI 회사는 어댑터(교체용 연결 부품)로 바꿔 끼웁니다: Gemini, OpenAI, 모의(mock).
 * - API 키는 .env 에서만 읽습니다. 키가 없으면 자동으로 모의 어댑터를 씁니다.
 * - 8초 안에 답이 없거나 실패하면 "분석 지연, 육안 확인 필요" 로 답합니다. 서버는 멈추지 않습니다.
 * - 결과는 담당자 확인용입니다. 장비를 직접 제어하지 않습니다.
 */

import {
  DEFAULT_SPOT_QUERY,
  SPOT_CHECK_FALLBACK_SUMMARY,
  SPOT_CHECK_FALLBACK_TTS,
  SpotCheckReqPayload,
  SpotCheckResPayload,
  SpotCheckStatus,
  SUMMARY_MAX_CHARS,
  truncateChars,
} from "../types/extendedProtocol";

/** 사용자 명세의 프롬프트 지침 원문입니다. 서버에만 둡니다. */
export const SPOT_CHECK_INSTRUCTION =
  "장황한 설명 금지. 공연 현장 스태프가 즉시 조치할 수 있도록 이상 여부(NORMAL/ISSUE_FOUND/UNCLEAR), 20자 이내 한 줄 요약(summary), 1~2문장의 짧은 음성 안내(tts_briefing)만 JSON으로 응답하라.";

/** GEMINI_MODEL 이 비었을 때 쓰는 모델. gemini-2.5-flash 는 새로 만든 키에서 404 로 막혀 바꿨습니다. */
export const DEFAULT_GEMINI_MODEL = "gemini-3.8-flash";

/** 음성 안내 최대 글자 수 (1~2문장) */
const SPOT_TTS_MAX_CHARS = 80;

export type VisionRequest = {
  prompt: string;
  imageBase64: string;
  mimeType: "image/jpeg";
  signal: AbortSignal;
};

/** 비전 AI 연결 부품이 지켜야 할 약속입니다. 답은 AI 가 준 글자 그대로 돌려줍니다. */
export interface VisionAdapter {
  readonly name: string;
  analyze(request: VisionRequest): Promise<string>;
}

export type MockVisionOptions = {
  /** 일부러 늦게 답하는 시간(밀리초). 타임아웃 시험에 씁니다. */
  delayMs?: number;
  /** true 면 오류를 던집니다. 실패 경로 시험에 씁니다. */
  fail?: boolean;
  /** 고정 답을 주고 싶을 때 씁니다. */
  fixedResponse?: string;
};

/**
 * 모의 어댑터. 키가 없거나 시험할 때 씁니다.
 * 질의에 "이상", "문제", "고장" 같은 말이 있으면 ISSUE_FOUND, 아니면 NORMAL 로 답합니다.
 * 기본 질의의 "이상 여부"는 묻는 말일 뿐이라 이상 신호로 보지 않습니다.
 */
export class MockVisionAdapter implements VisionAdapter {
  readonly name = "mock";
  lastPrompt: string | null = null;
  callCount = 0;
  private readonly options: MockVisionOptions;

  constructor(options: MockVisionOptions = {}) {
    this.options = options;
  }

  analyze(request: VisionRequest): Promise<string> {
    this.callCount += 1;
    this.lastPrompt = request.prompt;
    const delay = this.options.delayMs ?? 30;

    return new Promise<string>((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.options.fail) {
          reject(new Error("모의 어댑터 오류"));
          return;
        }
        if (this.options.fixedResponse) {
          resolve(this.options.fixedResponse);
          return;
        }
        const query = (request.prompt.split("질의:")[1] ?? "").replace(/이상\s*여부/g, "");
        const issue = /이상|문제|고장|불꽃|연기|ISSUE/i.test(query);
        resolve(
          JSON.stringify(
            issue
              ? { status: "ISSUE_FOUND", summary: "모의 분석: 확인 필요", tts_briefing: "모의 분석 결과 이상이 의심됩니다. 현장을 확인해 주세요." }
              : { status: "NORMAL", summary: "모의 분석: 이상 없음", tts_briefing: "모의 분석 결과 이상이 없습니다." }
          )
        );
      }, delay);

      request.signal.addEventListener(
        "abort",
        () => {
          clearTimeout(timer);
          reject(new Error("요청이 취소되었습니다"));
        },
        { once: true }
      );
    });
  }
}

/** Gemini 비전 어댑터. 키는 GEMINI_API_KEY, 모델은 GEMINI_MODEL 에서 읽습니다. */
export class GeminiVisionAdapter implements VisionAdapter {
  readonly name = "gemini";
  constructor(private readonly apiKey: string, private readonly model: string) {}

  async analyze(request: VisionRequest): Promise<string> {
    const url = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(this.model)}:generateContent`;
    const response = await fetch(url, {
      method: "POST",
      signal: request.signal,
      headers: {
        "Content-Type": "application/json",
        // 키는 주소가 아니라 머리글에 넣어 로그에 남지 않게 합니다.
        "x-goog-api-key": this.apiKey,
      },
      body: JSON.stringify({
        contents: [
          {
            role: "user",
            parts: [
              { text: request.prompt },
              { inline_data: { mime_type: request.mimeType, data: request.imageBase64 } },
            ],
          },
        ],
        generationConfig: {
          responseMimeType: "application/json",
          temperature: 0.2,
          maxOutputTokens: 1024,
          // 2.5 Flash 는 기본으로 '생각' 토큰을 써서 8초 제한과 출력 한도를 넘기기 쉽습니다. 짧은 판정만 필요해 끕니다.
          ...(/2\.5-flash/.test(this.model) ? { thinkingConfig: { thinkingBudget: 0 } } : {}),
        },
      }),
    });
    if (!response.ok) {
      throw new Error(`Gemini 응답 오류 ${response.status} ${await this.errorReason(response)}`.trim());
    }
    const data = (await response.json()) as {
      candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
    };
    const text = data.candidates?.[0]?.content?.parts?.map((part) => part.text ?? "").join("") ?? "";
    if (!text) {
      throw new Error("Gemini 응답이 비어 있습니다");
    }
    return text;
  }

  /** 오류 본문에서 상태 이름과 짧은 설명만 꺼냅니다. 혹시 키가 섞여 있으면 지웁니다. */
  private async errorReason(response: Response): Promise<string> {
    try {
      const body = (await response.json()) as { error?: { status?: string; message?: string } };
      const reason = `${body.error?.status ?? ""} ${body.error?.message ?? ""}`.trim().slice(0, 120);
      return this.apiKey ? reason.split(this.apiKey).join("***") : reason;
    } catch {
      return "";
    }
  }
}

/** OpenAI 비전 어댑터. 키는 OPENAI_API_KEY, 모델은 OPENAI_MODEL 에서 읽습니다. */
export class OpenAIVisionAdapter implements VisionAdapter {
  readonly name = "openai";
  constructor(private readonly apiKey: string, private readonly model: string) {}

  async analyze(request: VisionRequest): Promise<string> {
    const response = await fetch("https://api.openai.com/v1/chat/completions", {
      method: "POST",
      signal: request.signal,
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${this.apiKey}`,
      },
      body: JSON.stringify({
        model: this.model,
        temperature: 0.2,
        max_tokens: 256,
        response_format: { type: "json_object" },
        messages: [
          {
            role: "user",
            content: [
              { type: "text", text: request.prompt },
              { type: "image_url", image_url: { url: `data:${request.mimeType};base64,${request.imageBase64}` } },
            ],
          },
        ],
      }),
    });
    if (!response.ok) {
      throw new Error(`OpenAI 응답 오류 ${response.status}`);
    }
    const data = (await response.json()) as {
      choices?: Array<{ message?: { content?: string } }>;
    };
    const text = data.choices?.[0]?.message?.content ?? "";
    if (!text) {
      throw new Error("OpenAI 응답이 비어 있습니다");
    }
    return text;
  }
}

/**
 * 환경 변수로 어댑터를 고릅니다.
 * VISION_PROVIDER = gemini | openai | mock. 키가 없으면 무조건 mock 입니다.
 */
export function createVisionAdapterFromEnv(env: NodeJS.ProcessEnv = process.env): VisionAdapter {
  const provider = (env.VISION_PROVIDER ?? "").trim().toLowerCase();
  const geminiKey = (env.GEMINI_API_KEY ?? "").trim();
  const openaiKey = (env.OPENAI_API_KEY ?? "").trim();

  if ((provider === "gemini" || provider === "") && geminiKey) {
    return new GeminiVisionAdapter(geminiKey, (env.GEMINI_MODEL ?? "").trim() || DEFAULT_GEMINI_MODEL);
  }
  if ((provider === "openai" || provider === "") && openaiKey) {
    return new OpenAIVisionAdapter(openaiKey, (env.OPENAI_MODEL ?? "").trim() || "gpt-4o-mini");
  }
  return new MockVisionAdapter();
}

export type SpotCheckInput = {
  requestId: string;
  payload: SpotCheckReqPayload;
  contextLine: string;
};

export type SpotCheckOutcome = {
  result: SpotCheckResPayload;
  /** ok: AI 답 사용, timeout: 8초 초과, error: 실패·형식 오류, invalid: 사진 문제 */
  path: "ok" | "timeout" | "error" | "invalid";
  elapsedMs: number;
  adapter: string;
  /** 실패했을 때의 짧은 까닭(기록용). 키 값은 들어가지 않습니다. */
  detail?: string;
};

export class SpotCheckAnalyzer {
  private adapter: VisionAdapter;
  private readonly timeoutMs: number;
  private readonly maxImageBytes: number;

  constructor(adapter: VisionAdapter, timeoutMs = 8_000, maxImageBytes = 4 * 1024 * 1024) {
    this.adapter = adapter;
    this.timeoutMs = timeoutMs;
    this.maxImageBytes = maxImageBytes;
  }

  get adapterName(): string {
    return this.adapter.name;
  }

  /** 운영 중 어댑터를 바꿉니다. 시험에서 느린 어댑터로 바꿀 때도 씁니다. */
  setAdapter(adapter: VisionAdapter): void {
    this.adapter = adapter;
  }

  /** 공연 문맥과 질의를 묶은 프롬프트입니다. */
  buildPrompt(locationHint: string, queryText: string, contextLine: string): string {
    return [
      SPOT_CHECK_INSTRUCTION,
      '응답 형식: {"status":"NORMAL|ISSUE_FOUND|UNCLEAR","summary":"20자 이내","tts_briefing":"1~2문장"}',
      `공연 문맥: ${contextLine}`,
      `촬영 위치: ${locationHint || "미지정"}`,
      `질의: ${queryText || DEFAULT_SPOT_QUERY}`,
    ].join("\n");
  }

  /**
   * 스팟 체크를 실행합니다. 이 함수는 절대 예외를 밖으로 던지지 않습니다.
   */
  async analyze(input: SpotCheckInput): Promise<SpotCheckOutcome> {
    const started = Date.now();
    const adapterName = this.adapter.name;
    const image = normalizeImage(input.payload.image_base64);

    if (!image) {
      return {
        result: {
          ref_id: input.requestId,
          status: "UNCLEAR",
          summary: "사진 없음, 다시 촬영 필요",
          tts_briefing: "사진을 받지 못했습니다. 다시 촬영해 주세요.",
        },
        path: "invalid",
        elapsedMs: Date.now() - started,
        adapter: adapterName,
      };
    }
    if (Math.floor((image.length * 3) / 4) > this.maxImageBytes) {
      return {
        result: {
          ref_id: input.requestId,
          status: "UNCLEAR",
          summary: "사진이 너무 큼, 육안 확인",
          tts_briefing: "사진이 너무 커서 분석하지 못했습니다. 육안으로 확인해 주세요.",
        },
        path: "invalid",
        elapsedMs: Date.now() - started,
        adapter: adapterName,
      };
    }

    const prompt = this.buildPrompt(
      String(input.payload.location_hint ?? ""),
      String(input.payload.query_text ?? "").trim(),
      input.contextLine
    );

    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | null = null;
    const timeout = new Promise<"timeout">((resolve) => {
      timer = setTimeout(() => {
        controller.abort();
        resolve("timeout");
      }, this.timeoutMs);
    });

    try {
      const raced = await Promise.race([
        this.adapter
          .analyze({ prompt, imageBase64: image, mimeType: "image/jpeg", signal: controller.signal })
          .then((text) => ({ text }))
          .catch((err: unknown) => ({ error: err })),
        timeout,
      ]);

      if (raced === "timeout") {
        return this.fallback(input.requestId, "timeout", started, adapterName);
      }
      if ("error" in raced) {
        const reason = raced.error instanceof Error ? raced.error.message : String(raced.error);
        return this.fallback(input.requestId, "error", started, adapterName, reason);
      }
      const parsed = parseVisionResponse(raced.text);
      if (!parsed) {
        return this.fallback(input.requestId, "error", started, adapterName, "AI 응답 형식이 맞지 않음");
      }
      return {
        result: { ref_id: input.requestId, ...parsed },
        path: "ok",
        elapsedMs: Date.now() - started,
        adapter: adapterName,
      };
    } catch {
      return this.fallback(input.requestId, "error", started, adapterName);
    } finally {
      if (timer) {
        clearTimeout(timer);
      }
    }
  }

  private fallback(
    requestId: string,
    path: "timeout" | "error",
    started: number,
    adapterName: string,
    detail?: string
  ): SpotCheckOutcome {
    return {
      result: {
        ref_id: requestId,
        status: "UNCLEAR",
        summary: SPOT_CHECK_FALLBACK_SUMMARY,
        tts_briefing: SPOT_CHECK_FALLBACK_TTS,
      },
      path,
      elapsedMs: Date.now() - started,
      adapter: adapterName,
      ...(detail ? { detail: detail.slice(0, 160) } : {}),
    };
  }
}

/** Base64 앞머리·공백을 지우고 형식을 확인합니다. 잘못되면 null. */
function normalizeImage(raw: unknown): string | null {
  if (typeof raw !== "string") {
    return null;
  }
  const cleaned = raw.replace(/^data:image\/jpe?g;base64,/i, "").replace(/\s+/g, "");
  if (cleaned.length < 8 || !/^[A-Za-z0-9+/]+={0,2}$/.test(cleaned)) {
    return null;
  }
  return cleaned;
}

/**
 * AI 가 준 글자에서 JSON 을 꺼내 검사합니다.
 * 상태 값이 틀리거나 요약이 비어 있으면 null 을 돌려 실패 경로로 보냅니다.
 */
export function parseVisionResponse(
  text: string
): { status: SpotCheckStatus; summary: string; tts_briefing: string } | null {
  const fenced = text.replace(/```(?:json)?/gi, "").trim();
  const start = fenced.indexOf("{");
  const end = fenced.lastIndexOf("}");
  if (start < 0 || end <= start) {
    return null;
  }
  let data: unknown;
  try {
    data = JSON.parse(fenced.slice(start, end + 1));
  } catch {
    return null;
  }
  if (typeof data !== "object" || data === null) {
    return null;
  }
  const record = data as Record<string, unknown>;
  const status = String(record.status ?? "").toUpperCase();
  if (status !== "NORMAL" && status !== "ISSUE_FOUND" && status !== "UNCLEAR") {
    return null;
  }
  const summary = truncateChars(String(record.summary ?? ""), SUMMARY_MAX_CHARS);
  if (!summary) {
    return null;
  }
  const tts = truncateChars(String(record.tts_briefing ?? summary), SPOT_TTS_MAX_CHARS);
  return { status, summary, tts_briefing: tts };
}
