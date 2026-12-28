# Smart-Watcher — 에이전트 안내

이 저장소에는 공연장 현장 감시용 코드가 들어갑니다.
`main`에 세 부분이 모두 들어 있습니다: iPad 앱 StageSentinel(PR #1), 중앙 허브 `SensorHubModule/`(PR #2·#3), iPhone 앱 `StageMobileEye/`(PR #4).

## 먼저 읽을 것

- `전체구조안내서.md` — 구조·연결 주소·주의사항의 원본. 이 파일과 다르면 안내서가 맞습니다.

## 실행·검사

1. `SensorHubModule` 폴더로 갑니다.
2. `npm install`
3. `npm test` — 실제 기기 없이 1단계(가짜 iPad)와 2단계(iPad→허브→iPhone, 모의 AI) 시험, 스마트큐 제안 시험을 합니다.
4. 허브만 켜려면 `npm start`

기본 주소: iPad `ws://0.0.0.0:8090/sensor`, iPhone `ws://0.0.0.0:8090/mobile`  
포트 변경: 환경 변수 또는 `.env`의 `SENSOR_HUB_PORT`

iPhone 앱: `cd StageMobileEye && xcodegen generate` 후 iPhone 시뮬레이터로 `xcodebuild ... CODE_SIGNING_ALLOWED=NO build` (안내서 7-5절)

## 꼭 지킬 것

- 전역 앱 보호·서버 분리·배포 보안은 `.cursor/rules/app-protection.mdc`(Grok Build Master Rules)를 절대 규칙으로 따른다.
- 현장 감지 신호로 음향·조명·영상·인터컴 **장비를 직접 제어하지 않습니다.** 담당자 확인용 알림만 나눕니다. 스마트큐에도 "제안"만 보내며 `/api/go`는 부르지 않습니다.
- 비밀 값(비밀번호, 토큰, API 키)은 코드·문서·커밋에 쓰지 않습니다. 비전 AI 키는 `SensorHubModule/.env`에만 두고, 양식 `.env.example`만 커밋합니다. 키가 없으면 모의 어댑터로 동작합니다.
- AI 프롬프트와 판단 규칙은 허브(서버)에만 둡니다. 기기 앱에 넣지 않습니다.
- `node_modules/`, `dist/`, `EXE/`, `tmp_snapshots/`, `.env`는 커밋하지 않습니다.
- iPad 앱 브랜치(`cursor/stagesentinel-ipad-dc6a`), PR #2·#3 브랜치에 이 작업을 직접 올리지 않습니다. 허브 수정은 PR #3 브랜치에서 합니다.
- iPhone 앱 메시지 이름은 `SensorHubModule/types/extendedProtocol.ts`와 똑같이 둡니다.

## 작업 방식 (Cursor 공통)

- 시작 전에 `git status`와 현재 브랜치를 확인합니다.
- 새 작업은 최신 `main`에서 새 브랜치로 합니다. Cursor는 `cursor/<짧은-설명>-<4자리>`를 씁니다.
- `main`에 강제 푸시하지 않습니다.
- 구조가 바뀌면 `전체구조안내서.md`도 고칩니다.
- 작업을 마치거나 멈출 때 `작업일지.md`와 `작업인계.md`를 갱신합니다.
- 기본 작업 기기는 맥미니입니다.

## 비밀 열쇠 위치와 제미나이 키 교체

- API 키는 맥미니 Dev 폴더의 `/Users/anyplan/Dev/.pass` 파일에 들어 있습니다.
- 키 값은 코드·문서·채팅·로그·깃허브에 적지 않습니다. 필요할 때만 그 파일에서 읽어 이 프로젝트의 비밀 파일(`.env`, `.env.local`, 비밀암호 파일 등)에 넣습니다.
- 기존 제미나이(Gemini) API 키가 바뀌었습니다. 이 프로젝트가 `GEMINI_API_KEY` 또는 제미나이를 쓰면, 예전 키를 그대로 두지 말고 `.pass`의 새 제미나이 키로 교체합니다.
- 클라우드 비밀 저장소(Firebase Secret 등)에 제미나이 키가 있으면 거기도 새 키로 바꿉니다.

## iPad 앱 (StageSentinel, PR #1로 main 머지됨)

- Xcode로 `StageSentinel.xcodeproj`를 열고 iPad 시뮬레이터 또는 실제 iPad로 실행합니다.
- 시뮬레이터 빌드 예:
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project StageSentinel.xcodeproj -scheme StageSentinel -destination 'platform=iOS Simulator,name=Ctrl-iPadPro' -configuration Debug CODE_SIGNING_ALLOWED=NO build`
- 감지 필터(`EventFilterEngine.swift`)를 고치면 위 명령의 `build`를 `test`로 바꿔 시험합니다. 정상 상황에서 사건이 생기지 않는 시험도 함께 통과해야 합니다.
- 외부 AI/ML 라이브러리를 넣지 않습니다. 음향 분석은 Accelerate(vDSP)만 씁니다.
- iPad 앱에는 비밀 파일이 없습니다. 서버 주소는 설정 화면에서만 입력합니다.
- 빌드 결과(`build/`, `DerivedData/`, `.derived/`, `EXE/`)는 커밋하지 않습니다. Xcode 빌드는 Mac에서만 됩니다.
- 커밋하지 않은 변경은 사용자 작업일 수 있으니 지우거나 덮어쓰지 않습니다. `main` 히스토리를 다시 쓰지 않습니다.

## 실행 파일 (EXE 폴더)

- 만든 설치·실행 파일은 `EXE/<기기>/`에 둡니다. 기기 폴더: `아이패드`, `아이폰`
- 파일 이름: `<앱이름>-<기기>-<버전>[-빌드N][-아키텍처].<확장자>`
- `EXE/`는 git에 올리지 않습니다.
