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

## iPad 앱 (StageSentinel, PR #1로 main 머지됨)

- Xcode로 `StageSentinel.xcodeproj`를 열고 iPad 시뮬레이터 또는 실제 iPad로 실행합니다.
- 시뮬레이터 빌드 예:
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project StageSentinel.xcodeproj -scheme StageSentinel -destination 'platform=iOS Simulator,name=Ctrl-iPadPro' -configuration Debug CODE_SIGNING_ALLOWED=NO build`
- 외부 AI/ML 라이브러리를 넣지 않습니다. 음향 분석은 Accelerate(vDSP)만 씁니다.
- iPad 앱에는 비밀 파일이 없습니다. 서버 주소는 설정 화면에서만 입력합니다.
- 빌드 결과(`build/`, `DerivedData/`, `.derived/`, `EXE/`)는 커밋하지 않습니다. Xcode 빌드는 Mac에서만 됩니다.
- 커밋하지 않은 변경은 사용자 작업일 수 있으니 지우거나 덮어쓰지 않습니다. `main` 히스토리를 다시 쓰지 않습니다.

## 실행 파일 (EXE 폴더)

- 만든 설치·실행 파일은 `EXE/<기기>/`에 둡니다. 기기 폴더: `아이패드`, `아이폰`
- 파일 이름: `<앱이름>-<기기>-<버전>[-빌드N][-아키텍처].<확장자>`
- `EXE/`는 git에 올리지 않습니다.
