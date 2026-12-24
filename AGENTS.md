# Smart-Watcher (StageSentinel) — 에이전트 안내

깨진 액정 iPad Pro 3세대를 공연장 현장 감시 센서(눈·귀)와 실시간 신호 중계기로 쓰는 iPadOS 네이티브 앱입니다.
Xcode 프로젝트는 `StageSentinel.xcodeproj` 입니다.

## 먼저 읽을 것

- `전체구조안내서.md` — 구조·연결 주소·주의사항의 원본. 이 파일과 다르면 안내서가 맞습니다.

## 실행·검사

1. Xcode로 `StageSentinel.xcodeproj`를 엽니다.
2. 실행 대상에서 iPad 시뮬레이터 또는 실제 iPad를 고르고 실행합니다.
3. 시뮬레이터 빌드 예:
   `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project StageSentinel.xcodeproj -scheme StageSentinel -destination 'platform=iOS Simulator,name=Ctrl-iPadPro' -configuration Debug CODE_SIGNING_ALLOWED=NO build`

## 꼭 지킬 것

- 전역 앱 보호·서버 분리·배포 보안은 `.cursor/rules/app-protection.mdc`(Grok Build Master Rules)를 절대 규칙으로 따른다.
- 외부 AI/ML 라이브러리를 넣지 않습니다. 음향 분석은 Accelerate(vDSP)만 씁니다.
- 비밀 값(비밀번호, 토큰, API 키)은 코드·문서·커밋에 쓰지 않습니다. 이 앱에는 비밀 파일이 없습니다. 서버 주소는 설정 화면에서만 입력합니다.
- 빌드 결과(`build/`, `DerivedData/`, `.derived/`, `EXE/`)는 커밋하지 않습니다.
- Xcode 빌드는 Mac에서만 됩니다.

## 작업 방식 (Cursor 공통)

- 시작 전에 `git status`와 현재 브랜치를 확인합니다. 커밋하지 않은 변경은 사용자 작업일 수 있으니 지우거나 덮어쓰지 않습니다.
- 새 작업은 최신 `main`에서 새 브랜치로 합니다. Cursor는 `cursor/<짧은-설명>-<4자리>`를 씁니다. 끝나면 PR로 `main`에 합칩니다.
- `main`에 강제 푸시하지 않고, 히스토리를 다시 쓰지 않습니다.
- 구조, 실행 명령, 데이터 경로, 주의사항이 바뀌면 같은 PR에서 `전체구조안내서.md`도 고칩니다.
- 작업을 마치거나 멈출 때 `작업일지.md` 맨 위에 항목을 하나 추가하고, `작업인계.md`의 진행 중·다음 할 일을 갱신합니다.
- 기본 작업 기기는 맥미니(`juns-macmini`)입니다.

## 실행 파일 (EXE 폴더)

- 만든 설치·실행 파일은 `EXE/<기기>/`에 둡니다. 기기 폴더: `아이패드`
- 파일 이름: `<앱이름>-<기기>-<버전>[-빌드N][-아키텍처].<확장자>`
- `EXE/`는 git에 올리지 않습니다.
