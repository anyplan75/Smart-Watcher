// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// URLSessionWebSocketTask 로 현장 서버와 UTF-8 JSON을 주고받습니다.
// 연결이 끊기면 2초마다 다시 붙고, 끊긴 동안의 사건은 쌓지 않고 버립니다.

import Combine
import Foundation

/// 웹소켓 연결 상태입니다.
enum SocketState: String {
    case disconnected = "끊김"
    case connecting = "연결 중"
    case connected = "연결됨"
}

final class WebSocketClient: NSObject, ObservableObject {
    @Published private(set) var state: SocketState = .disconnected
    @Published private(set) var lastErrorText: String = ""

    var onAck: ((AckPayload) -> Void)?
    var onCommand: ((CommandPayload) -> Void)?

    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var urlString: String = SensorSettings.default.serverURL
    private var sourceName: String = SensorSettings.default.deviceName
    private var shouldRun = false
    private var reconnectWork: DispatchWorkItem?
    private var heartbeatTimer: Timer?
    private var sequence = 0
    private let sendQueue = DispatchQueue(label: "StageSentinel.socket.send")

    /// 하트비트에 실을 최신 상태입니다. 앱 본체가 주기적으로 갱신합니다.
    var heartbeatProvider: (() -> HeartbeatPayload)?

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 8
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func configure(urlString: String, sourceName: String) {
        self.urlString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceName = sourceName
    }

    /// 연결을 시작하고, 끊기면 자동으로 다시 붙습니다.
    func connect() {
        shouldRun = true
        openSocket()
        startHeartbeat()
    }

    func disconnect() {
        shouldRun = false
        reconnectWork?.cancel()
        reconnectWork = nil
        stopHeartbeat()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        DispatchQueue.main.async { [weak self] in
            self?.state = .disconnected
        }
    }

    /// 설정 화면의 연결 테스트. 잠깐 붙었다가 끊습니다.
    func testConnection(urlString: String, completion: @escaping (Bool, String) -> Void) {
        guard let url = URL(string: urlString), url.scheme == "ws" || url.scheme == "wss" else {
            completion(false, "주소는 ws:// 로 시작해야 합니다")
            return
        }
        let probe = session.webSocketTask(with: url)
        probe.resume()
        let pingPayload = SignalCodec.encodeHeartbeat(
            id: "hb_test",
            source: sourceName,
            payload: HeartbeatPayload(
                status: MonitorStatus.paused.rawValue,
                battery_pct: 0,
                is_charging: false,
                thermal_state: ThermalLabel.nominal.rawValue,
                fps: 0
            )
        ) ?? "{\"type\":\"HEARTBEAT\"}"
        probe.send(.string(pingPayload)) { error in
            if let error {
                probe.cancel(with: .goingAway, reason: nil)
                completion(false, "연결 실패: \(error.localizedDescription)")
                return
            }
            probe.sendPing { pingError in
                probe.cancel(with: .normalClosure, reason: nil)
                if let pingError {
                    completion(false, "응답 없음: \(pingError.localizedDescription)")
                } else {
                    completion(true, "서버와 연결되었습니다")
                }
            }
        }
    }

    /// 연결이 살아 있을 때만 사건을 보냅니다. 끊겨 있으면 즉시 폐기합니다.
    @discardableResult
    func sendEvent(_ event: FilteredEvent) -> String? {
        guard state == .connected, let task else {
            return nil
        }
        sequence += 1
        let eventId = SignalCodec.makeEventId(sequence: sequence)
        let payload = EventPayload(
            category: event.code.category.rawValue,
            code: event.code.rawValue,
            severity: event.code.severity.rawValue,
            confidence: event.confidence,
            zone: event.zone,
            targets: event.code.targets.map { $0.rawValue },
            metrics: event.metrics,
            message: event.message
        )
        guard let text = SignalCodec.encodeEvent(id: eventId, source: sourceName, payload: payload) else {
            return nil
        }
        sendQueue.async {
            task.send(.string(text)) { _ in }
        }
        return eventId
    }

    func sendHeartbeatNow() {
        guard state == .connected, let task, let provider = heartbeatProvider else { return }
        sequence += 1
        let payload = provider()
        let beatId = "hb_\(SignalCodec.nowMillis())_\(String(format: "%02d", sequence % 100))"
        guard let text = SignalCodec.encodeHeartbeat(id: beatId, source: sourceName, payload: payload) else {
            return
        }
        sendQueue.async {
            task.send(.string(text)) { _ in }
        }
    }

    // MARK: - 내부 연결

    private func openSocket() {
        reconnectWork?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil

        guard let url = URL(string: urlString), url.scheme == "ws" || url.scheme == "wss" else {
            DispatchQueue.main.async { [weak self] in
                self?.state = .disconnected
                self?.lastErrorText = "웹소켓 주소가 올바르지 않습니다"
            }
            scheduleReconnect()
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.state = .connecting
        }

        let newTask = session.webSocketTask(with: url)
        task = newTask
        newTask.resume()
        listen(on: newTask)
        // 연결 직후 한 번 핑을 보내 실제로 열렸는지 확인합니다.
        newTask.sendPing { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.handleDrop()
            } else {
                DispatchQueue.main.async {
                    self.state = .connected
                    self.lastErrorText = ""
                }
                self.sendHeartbeatNow()
            }
        }
    }

    private func listen(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.handleDrop()
            case .success(let message):
                self.handle(message)
                if self.task === task {
                    self.listen(on: task)
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let text: String?
        switch message {
        case .string(let value):
            text = value
        case .data(let data):
            text = String(data: data, encoding: .utf8)
        @unknown default:
            text = nil
        }
        guard let text, let header = SignalCodec.decodeHeader(text) else { return }

        if header.type == SignalType.ack.rawValue, let envelope = SignalCodec.decodeAck(text) {
            DispatchQueue.main.async { [weak self] in
                self?.onAck?(envelope.payload)
            }
        } else if header.type == SignalType.command.rawValue, let envelope = SignalCodec.decodeCommand(text) {
            DispatchQueue.main.async { [weak self] in
                self?.onCommand?(envelope.payload)
            }
        }
    }

    private func handleDrop() {
        DispatchQueue.main.async { [weak self] in
            self?.state = .disconnected
        }
        task = nil
        scheduleReconnect()
    }

    /// 명세: 끊기면 2초 간격으로 다시 접속합니다.
    private func scheduleReconnect() {
        guard shouldRun else { return }
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.shouldRun else { return }
            self.openSocket()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private func startHeartbeat() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heartbeatTimer?.invalidate()
            self.heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                self?.sendHeartbeatNow()
            }
        }
    }

    private func stopHeartbeat() {
        DispatchQueue.main.async { [weak self] in
            self?.heartbeatTimer?.invalidate()
            self?.heartbeatTimer = nil
        }
    }
}

extension WebSocketClient: URLSessionWebSocketDelegate {
    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocolName: String?
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.state = .connected
            self?.lastErrorText = ""
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        handleDrop()
    }
}
