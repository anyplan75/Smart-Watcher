# StageMobileEye

공연장 스태프용 iPhone 보조 앱입니다. 허브(SensorHubModule)의 경보를 진동·이어폰 음성·화면으로 받고,
필요할 때만 사진 한 장으로 스팟 체크를 요청합니다. 장비를 제어하지 않습니다.

- iPhone 11 Pro 이상, iOS 16 이상
- 허브 주소: 앱의 톱니 버튼 → 1순위(현장 로컬망), 2순위(외부 사설망)

## 빌드

```
cd StageMobileEye
xcodegen generate
xcodebuild -project StageMobileEye.xcodeproj -scheme StageMobileEye \
  -destination 'platform=iOS Simulator,name=<iPhone 시뮬레이터>' CODE_SIGNING_ALLOWED=NO build
```

자세한 구조와 메시지 모양은 저장소 맨 위 `전체구조안내서.md` 5절·7절을 봅니다.
