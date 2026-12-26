/**
 * Copyright © 2026 anyplan. All Rights Reserved.
 * secretConfig — 비밀 파일(.env)을 읽어 process.env 에 넣습니다.
 *
 * 키 값은 코드에 적지 않습니다. SensorHubModule/.env 에만 두고, 저장소에는 .env.example 만 올립니다.
 * 다른 위치의 파일을 쓰려면 환경 변수 SENSOR_HUB_ENV_FILE 에 경로를 줍니다.
 * 이미 설정된 환경 변수는 덮어쓰지 않습니다. 파일이 없으면 아무 일도 하지 않습니다.
 */

import fs from "fs";
import path from "path";

/** 읽은 변수 이름 목록을 돌려줍니다. 값은 절대 돌려주거나 기록하지 않습니다. */
export function loadSecretFile(filePath?: string): string[] {
  const target = filePath ?? process.env.SENSOR_HUB_ENV_FILE ?? path.resolve(process.cwd(), ".env");
  let text: string;
  try {
    text = fs.readFileSync(target, "utf8");
  } catch {
    return [];
  }

  const loaded: string[] = [];
  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) {
      continue;
    }
    const eq = line.indexOf("=");
    if (eq <= 0) {
      continue;
    }
    const name = line.slice(0, eq).trim();
    if (!/^[A-Z][A-Z0-9_]*$/.test(name)) {
      continue;
    }
    let value = line.slice(eq + 1).trim();
    if ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'"))) {
      value = value.slice(1, -1);
    }
    if (process.env[name] === undefined) {
      process.env[name] = value;
      loaded.push(name);
    }
  }
  return loaded;
}
