/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * SnapshotStore — iPad가 사건과 함께 보낸 사진(Base64 JPEG)을 풀어서 잠깐 보관하고,
 * iPhone이 카드를 눌렀을 때 GET /snapshots/{eventId}.jpg 로 내려줍니다.
 *
 * 최근 200장 또는 2시간이 지난 사진은 자동으로 지웁니다.
 */

import fs from "fs";
import http from "http";
import path from "path";
import { DEFAULT_EXTENDED_OPTIONS, ExtendedHubOptions } from "../types/extendedProtocol";

type StoredSnapshot = {
  eventId: string;
  savedAt: number;
  /** memory 방식일 때만 사진 바이트를 들고 있습니다. */
  bytes: Buffer | null;
  /** disk 방식일 때 저장한 파일 경로 */
  filePath: string | null;
  size: number;
};

export type SnapshotSaveResult =
  | { ok: true; eventId: string; urlPath: string; size: number }
  | { ok: false; reason: string };

/** 파일 이름으로 써도 안전한 사건 번호만 받습니다. (경로 공격 방지) */
const SAFE_EVENT_ID = /^[A-Za-z0-9_-]{1,128}$/;
const URL_PATTERN = /^\/snapshots\/([A-Za-z0-9_-]{1,128})\.jpg$/;

export class SnapshotStore {
  private readonly options: ExtendedHubOptions;
  /** 저장 순서를 지키려고 Map 을 씁니다. 먼저 넣은 사진이 앞에 있습니다. */
  private readonly items = new Map<string, StoredSnapshot>();
  private cleanupTimer: ReturnType<typeof setInterval> | null = null;
  private readonly baseDir: string;

  constructor(options: Partial<ExtendedHubOptions> = {}) {
    this.options = { ...DEFAULT_EXTENDED_OPTIONS, ...options };
    this.baseDir = path.resolve(this.options.snapshotDir);
  }

  /** 1분마다 오래된 사진을 정리합니다. */
  startAutoCleanup(intervalMs = 60_000): void {
    if (this.cleanupTimer) {
      return;
    }
    this.cleanupTimer = setInterval(() => this.prune(), intervalMs);
    this.cleanupTimer.unref?.();
  }

  stopAutoCleanup(): void {
    if (this.cleanupTimer) {
      clearInterval(this.cleanupTimer);
      this.cleanupTimer = null;
    }
  }

  get count(): number {
    return this.items.size;
  }

  has(eventId: string): boolean {
    return this.items.has(eventId);
  }

  /** iPhone 에 알려 줄 사진 주소입니다. 공개 주소가 없으면 경로만 돌려줍니다. */
  urlFor(eventId: string): string {
    const urlPath = `/snapshots/${eventId}.jpg`;
    const base = this.options.publicBaseUrl.replace(/\/+$/, "");
    return base ? `${base}${urlPath}` : urlPath;
  }

  /**
   * Base64 JPEG 를 풀어서 저장합니다.
   * 잘못된 값이면 저장하지 않고 이유만 돌려줍니다. 서버는 멈추지 않습니다.
   */
  saveBase64(eventId: string, jpegBase64: string, now = Date.now()): SnapshotSaveResult {
    if (!SAFE_EVENT_ID.test(eventId)) {
      return { ok: false, reason: "사건 번호에 쓸 수 없는 글자가 있습니다" };
    }
    if (typeof jpegBase64 !== "string" || jpegBase64.length === 0) {
      return { ok: false, reason: "사진 값이 비어 있습니다" };
    }

    // "data:image/jpeg;base64," 머리말이 붙어 와도 받아 줍니다.
    const cleaned = jpegBase64.replace(/^data:image\/jpe?g;base64,/i, "").replace(/\s+/g, "");
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(cleaned)) {
      return { ok: false, reason: "Base64 형식이 아닙니다" };
    }
    // 디코딩 전에 크기를 어림해 너무 큰 사진은 바로 거절합니다.
    if (Math.floor((cleaned.length * 3) / 4) > this.options.snapshotMaxBytes) {
      return { ok: false, reason: "사진이 너무 큽니다" };
    }

    const bytes = Buffer.from(cleaned, "base64");
    if (!isJpeg(bytes)) {
      return { ok: false, reason: "JPEG 사진이 아닙니다" };
    }

    this.remove(eventId);

    let filePath: string | null = null;
    if (this.options.snapshotStorage === "disk") {
      try {
        fs.mkdirSync(this.baseDir, { recursive: true });
        filePath = path.join(this.baseDir, `${eventId}.jpg`);
        fs.writeFileSync(filePath, bytes);
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { ok: false, reason: `사진 파일 저장 실패: ${message}` };
      }
    }

    this.items.set(eventId, {
      eventId,
      savedAt: now,
      bytes: this.options.snapshotStorage === "memory" ? bytes : null,
      filePath,
      size: bytes.length,
    });
    this.prune(now);

    return { ok: true, eventId, urlPath: `/snapshots/${eventId}.jpg`, size: bytes.length };
  }

  /** 저장한 사진 바이트를 꺼냅니다. 없거나 지워졌으면 null. */
  read(eventId: string, now = Date.now()): Buffer | null {
    const item = this.items.get(eventId);
    if (!item) {
      return null;
    }
    if (now - item.savedAt > this.options.snapshotMaxAgeMs) {
      this.remove(eventId);
      return null;
    }
    if (item.bytes) {
      return item.bytes;
    }
    if (item.filePath) {
      try {
        return fs.readFileSync(item.filePath);
      } catch {
        this.items.delete(eventId);
        return null;
      }
    }
    return null;
  }

  /** 200장 초과분과 2시간이 지난 사진을 지웁니다. */
  prune(now = Date.now()): void {
    for (const item of Array.from(this.items.values())) {
      if (now - item.savedAt > this.options.snapshotMaxAgeMs) {
        this.remove(item.eventId);
      }
    }
    while (this.items.size > this.options.snapshotMaxCount) {
      const oldest = this.items.keys().next().value;
      if (oldest === undefined) {
        break;
      }
      this.remove(oldest);
    }
  }

  /** 모든 사진을 지웁니다. 허브를 끌 때 씁니다. */
  clear(): void {
    for (const eventId of Array.from(this.items.keys())) {
      this.remove(eventId);
    }
  }

  /**
   * HTTP 요청이 사진 주소면 처리하고 true 를 돌려줍니다.
   * 사진 주소가 아니면 false 를 돌려 다른 처리기에 넘깁니다.
   */
  handleHttp(req: http.IncomingMessage, res: http.ServerResponse): boolean {
    const rawPath = (req.url ?? "").split("?")[0];
    if (!rawPath.startsWith("/snapshots/")) {
      return false;
    }
    if (req.method !== "GET" && req.method !== "HEAD") {
      res.writeHead(405, { Allow: "GET, HEAD" });
      res.end();
      return true;
    }
    const match = URL_PATTERN.exec(rawPath);
    if (!match) {
      res.writeHead(400, { "Content-Type": "text/plain; charset=utf-8" });
      res.end("잘못된 사진 주소");
      return true;
    }
    const bytes = this.read(match[1]);
    if (!bytes) {
      res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
      res.end("사진 없음");
      return true;
    }
    res.writeHead(200, {
      "Content-Type": "image/jpeg",
      "Content-Length": bytes.length,
      "Cache-Control": "private, max-age=600",
    });
    if (req.method === "HEAD") {
      res.end();
    } else {
      res.end(bytes);
    }
    return true;
  }

  private remove(eventId: string): void {
    const item = this.items.get(eventId);
    if (!item) {
      return;
    }
    this.items.delete(eventId);
    if (item.filePath) {
      try {
        fs.unlinkSync(item.filePath);
      } catch {
        // 이미 지워진 파일은 무시합니다.
      }
    }
  }
}

/** JPEG 는 FF D8 로 시작해서 FF D9 로 끝납니다. */
export function isJpeg(bytes: Buffer): boolean {
  return (
    bytes.length >= 4 &&
    bytes[0] === 0xff &&
    bytes[1] === 0xd8 &&
    bytes[bytes.length - 2] === 0xff &&
    bytes[bytes.length - 1] === 0xd9
  );
}
