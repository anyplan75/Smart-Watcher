# Smart-Watcher

공연장 현장 감시 프로젝트입니다.

- iPad 앱 StageSentinel: 깨진 액정 iPad Pro 3세대를 무대 감시 센서(눈·귀)로 쓰는 앱 (`StageSentinel.xcodeproj`)
- 중앙 허브 SensorHubModule: iPad·iPhone 소식을 받아 담당자 알림만 나눕니다. 파트 장비는 직접 제어하지 않습니다.
- iPhone 앱 StageMobileEye: 경보 확인과 수동 스팟 체크 전용 보조 앱입니다.

허브 실행과 시험은 `SensorHubModule/README.md`, iPhone 앱 빌드는 `StageMobileEye/README.md`, 전체 구조는 `전체구조안내서.md`를 보세요.

## iPad 앱 StageSentinel 열기

1. 맥에서 Xcode로 `StageSentinel.xcodeproj`를 엽니다.
2. iPad 시뮬레이터 또는 실제 iPad를 고르고 실행합니다.

외부 인공지능 라이브러리는 사용하지 않습니다.
