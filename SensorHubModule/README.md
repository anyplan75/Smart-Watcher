# SensorHubModule

StageSentinel iPad와 StageMobileEye iPhone이 보내는 웹소켓 JSON을 받아,
기기 생존을 감시하고 음향·조명·영상·인터컴 **담당자 확인용 알림**만 나누는 TypeScript 모듈입니다.
2단계부터 현장 사진 보관, 공연 문맥 필터, iPhone 경보, 비전 AI 스팟 체크를 합니다.

파트 장비를 직접 켜거나 끄지 않습니다.

## 실행

```
cd SensorHubModule
npm install
npm test            # 1단계 + 2단계 시험
npm start           # 허브 켜기
```

- iPad: `ws://<허브>:8080/sensor`
- iPhone: `ws://<허브>:8080/mobile`
- 사진: `GET /snapshots/{사건번호}.jpg`, 문맥: `GET·POST /context`, 상태: `GET /health`
- 포트를 바꾸려면 `SENSOR_HUB_PORT` 를 씁니다.

## 비전 AI 키

`.env.example` 을 같은 폴더에 `.env` 로 복사하고 키를 채웁니다. `.env` 는 깃허브에 올라가지 않습니다.
키가 없으면 모의(mock) 어댑터로 동작합니다. 자세한 내용은 저장소 맨 위 `전체구조안내서.md` 5절을 봅니다.
