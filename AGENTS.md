# Smart-Watcher — 에이전트 안내

이 저장소에는 공연장 현장 감시용 코드가 들어갑니다.
이 브랜치는 **SensorHubModule**(중앙 허브)만 다룹니다. iPad 앱은 다른 PR에 있습니다.

## 먼저 읽을 것

- `전체구조안내서.md` — 구조·연결 주소·주의사항의 원본. 이 파일과 다르면 안내서가 맞습니다.

## 실행·검사

1. `SensorHubModule` 폴더로 갑니다.
2. `npm install`
3. `npm test` — 실제 iPad 없이 모의 센서로 검증합니다.
4. 허브만 켜려면 `npm start`

기본 주소: `ws://0.0.0.0:8080/sensor`  
포트 변경: 환경 변수 `SENSOR_HUB_PORT`

## 꼭 지킬 것

- 전역 앱 보호·서버 분리·배포 보안은 `.cursor/rules/app-protection.mdc`(Grok Build Master Rules)를 절대 규칙으로 따른다.
- 현장 감지 신호로 음향·조명·영상·인터컴 **장비를 직접 제어하지 않습니다.** 담당자 확인용 알림만 나눕니다.
- 비밀 값(비밀번호, 토큰, API 키)은 코드·문서·커밋에 쓰지 않습니다. 이 모듈에는 비밀 파일이 없습니다.
- `node_modules/`, `dist/`, `EXE/`는 커밋하지 않습니다.
- iPad 앱 브랜치(`cursor/stagesentinel-ipad-dc6a`)에 이 작업을 올리지 않습니다.

## 작업 방식 (Cursor 공통)

- 시작 전에 `git status`와 현재 브랜치를 확인합니다.
- 새 작업은 최신 `main`에서 새 브랜치로 합니다. Cursor는 `cursor/<짧은-설명>-<4자리>`를 씁니다.
- `main`에 강제 푸시하지 않습니다.
- 구조가 바뀌면 `전체구조안내서.md`도 고칩니다.
- 작업을 마치거나 멈출 때 `작업일지.md`와 `작업인계.md`를 갱신합니다.
- 기본 작업 기기는 맥미니입니다.
