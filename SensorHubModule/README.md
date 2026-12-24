# SensorHubModule

StageSentinel iPad가 보내는 웹소켓 JSON을 받아, 기기 생존을 감시하고
음향·조명·영상·인터컴 **담당자 확인용 알림**만 나누는 TypeScript 모듈입니다.

파트 장비를 직접 켜거나 끄지 않습니다.

## 실행

```
cd SensorHubModule
npm install
npm test
```

기본 주소: `ws://0.0.0.0:8080/sensor`  
포트를 바꾸려면 환경 변수 `SENSOR_HUB_PORT` 를 씁니다.
