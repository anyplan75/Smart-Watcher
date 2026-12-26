//
//  MobileSocketClient.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  허브의 /mobile 웹소켓에 붙어 경보(MOBILE_ALERT)를 기다리고, 스팟 체크(SPOT_CHECK_REQ)를 보냅니다.
//
//  연결 순서:
//  1순위 현장 로컬망 (예: ws://192.168.0.10:8080/mobile)
//  2순위 외부 사설망 (예: ws://100.x.x.x:8080/mobile, Tailscale)
//  - 연결 시도나 생존 확인(핑)이 2초 안에 답이 없으면 바로 다음 순위로 넘어갑니다.
//  - 2순위로 붙어 있는 동안 10초마다 1순위를 몰래 두드려 보고, 살아나면 1순위로 되돌아갑니다.
//  평소에는 글자 메시지만 기다립니다. 카메라는 켜지 않습니다.
//

import Foundation

/// 어느 망으로 붙었는지입니다.
enum HubRoute: String {
    case primary
    case secondary

    var label: String {
        switch self {
        case .primary: return "현장 로컬망"
        case .secondary: return "외부 사설망"
        }
    }
}

/// 연결 상태
enum HubLinkState: Equatable {
    case idle
    case connecting(HubRoute)
    case connected(HubRoute)
    case offline

    var label: String {
        switch self {
        case .idle: return "연결 안 함"
        case .connecting(let route): return "\(route.label) 연결 중"
        case .connected(let route): return "\(route.label) 연결됨"
        case .offline: return "허브 연결 끊김"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// 한 번만 실행되게 막는 작은 깃발입니다. 응답과 시간 초과 중 먼저 온 쪽만 씁니다.
@MainActor
private final class OnceFlag {
    private var fired = false
    func fire() -> Bool {
        if fired { return false }
        fired = true
        return true
    }
}

@MainActor
final class MobileSocketClient: ObservableObject {
    /// 연결·생존 확인을 기다리는 최대 시간. 넘으면 다음 순위로 넘어갑니다.
    static let failoverTimeout: TimeInterval = 2
    /// 생존 확인(핑) 주기
    static let heartbeatInterval: TimeInterval = 3
    /// 2순위 연결 중 1순위 복구 확인 주기
    static let primaryProbeInterval: TimeInterval = 10
    /// 두 망 모두 안 될 때 다시 시도하는 간격
    static let retryInterval: TimeInterval = 3

    @Published private(set) var linkState: HubLinkState = .idle
    /// 지금 붙어 있는 허브 주소
    @Published private(set) var connectedURL: URL?
    /// 마지막으로 연결이 끊긴 까닭 (화면 표시용)
    @Published private(set) var lastDropReason: String?

    var onAlert: ((MobileAlertPayload, URL?) -> Void)?
    var onSpotResult: ((SpotCheckResPayload) -> Void)?

    private(set) var primaryURL: URL?
    private(set) var secondaryURL: URL?
    /// 허브에 알릴 이 iPhone 이름
    private(set) var deviceSource = "iphone_stage_eye_01"

    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var activeRoute: HubRoute?
    /// 연결을 새로 만들 때마다 올립니다. 옛 연결의 늦은 응답은 무시합니다.
    private var generation = 0
    private var heartbeatTimer: Timer?
    private var probeTimer: Timer?
    private var probeTask: URLSessionWebSocketTask?
    private var retryTimer: Timer?
    private var shouldRun = false
    private var seq = 0

    init() {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config)
    }

    // MARK: - 설정·시작·정지

    /// 주소를 바꿉니다. 이미 연결 중이면 1순위부터 다시 붙습니다.
    func configure(primary: String, secondary: String, deviceName: String) {
        let newPrimary = Self.parseURL(primary)
        let newSecondary = Self.parseURL(secondary)
        let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceSource = trimmedName.isEmpty ? "iphone_stage_eye_01" : trimmedName
        let changed = newPrimary != primaryURL || newSecondary != secondaryURL
        primaryURL = newPrimary
        secondaryURL = newSecondary
        if changed && shouldRun {
            teardown()
            connect(preferring: .primary)
        }
    }

    func start() {
        guard !shouldRun else { return }
        shouldRun = true
        connect(preferring: .primary)
    }

    func stop() {
        shouldRun = false
        teardown()
        linkState = .idle
    }

    /// 앱이 다시 앞으로 왔을 때 연결을 바로 점검합니다.
    func checkNow() {
        guard shouldRun else { return }
        if case .connecting = linkState { return }
        guard let task, linkState.isConnected else {
            teardown()
            connect(preferring: .primary)
            return
        }
        let gen = generation
        waitForPong(task) { [weak self] ok in
            guard let self, gen == self.generation, !ok else { return }
            self.handleDrop(reason: "다시 열었을 때 응답 없음")
        }
    }

    // MARK: - 보내기

    /// 스팟 체크 요청을 보냅니다. 보낸 요청의 id 를 돌려주고, 연결이 없으면 nil.
    func sendSpotCheck(locationHint: String, queryText: String, imageBase64: String) -> String? {
        guard let task, linkState.isConnected else { return nil }
        seq += 1
        let id = "spot_\(MobileProtocolCodec.nowMillis())_\(String(format: "%02d", seq % 100))"
        let payload = SpotCheckReqPayload(location_hint: locationHint, query_text: queryText, image_base64: imageBase64)
        guard let text = MobileProtocolCodec.encodeSpotCheck(id: id, source: deviceSource, payload: payload) else {
            return nil
        }
        let gen = generation
        task.send(.string(text)) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.handleDrop(reason: "보내기 실패")
            }
        }
        return id
    }

    // MARK: - 연결

    private func url(for route: HubRoute) -> URL? {
        route == .primary ? primaryURL : secondaryURL
    }

    private func connect(preferring route: HubRoute) {
        guard shouldRun else { return }
        let order: [HubRoute] = route == .primary ? [.primary, .secondary] : [.secondary, .primary]
        attempt(order: order, index: 0)
    }

    private func attempt(order: [HubRoute], index: Int) {
        guard shouldRun else { return }
        guard index < order.count else {
            linkState = .offline
            connectedURL = nil
            scheduleRetry()
            return
        }
        let route = order[index]
        guard let url = url(for: route) else {
            attempt(order: order, index: index + 1)
            return
        }

        closeMainTask()
        generation += 1
        let gen = generation
        linkState = .connecting(route)

        let newTask = session.webSocketTask(with: url)
        task = newTask
        newTask.resume()
        waitForPong(newTask) { [weak self] ok in
            guard let self, gen == self.generation else { return }
            if ok {
                self.didConnect(task: newTask, route: route, url: url)
            } else {
                self.attempt(order: order, index: index + 1)
            }
        }
    }

    private func didConnect(task: URLSessionWebSocketTask, route: HubRoute, url: URL) {
        retryTimer?.invalidate()
        retryTimer = nil
        activeRoute = route
        connectedURL = url
        linkState = .connected(route)
        receiveNext(task, gen: generation)
        startHeartbeat()
        if route == .secondary {
            startPrimaryProbe()
        } else {
            stopPrimaryProbe()
        }
    }

    /// 핑을 보내고 2초 안에 퐁이 오면 true.
    private func waitForPong(_ target: URLSessionWebSocketTask, completion: @escaping @MainActor (Bool) -> Void) {
        let once = OnceFlag()
        target.sendPing { error in
            Task { @MainActor in
                if once.fire() { completion(error == nil) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.failoverTimeout) {
            Task { @MainActor in
                if once.fire() { completion(false) }
            }
        }
    }

    private func receiveNext(_ target: URLSessionWebSocketTask, gen: Int) {
        target.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .success(let message):
                    self.handle(message)
                    self.receiveNext(target, gen: gen)
                case .failure:
                    self.handleDrop(reason: "수신 끊김")
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let text: String?
        switch message {
        case .string(let s): text = s
        case .data(let d): text = String(data: d, encoding: .utf8)
        @unknown default: text = nil
        }
        guard let text, let incoming = MobileProtocolCodec.decode(text) else { return }
        switch incoming {
        case .alert(let payload):
            onAlert?(payload, connectedURL)
        case .spotResult(let payload):
            onSpotResult?(payload)
        }
    }

    /// 끊김을 알아채면 다른 순위부터 바로 다시 붙습니다.
    private func handleDrop(reason: String) {
        guard shouldRun else { return }
        lastDropReason = reason
        let next: HubRoute = activeRoute == .primary ? .secondary : .primary
        activeRoute = nil
        connectedURL = nil
        stopHeartbeat()
        stopPrimaryProbe()
        connect(preferring: next)
    }

    private func scheduleRetry() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: Self.retryInterval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.connect(preferring: .primary)
            }
        }
    }

    // MARK: - 생존 확인

    private func startHeartbeat() {
        stopHeartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: Self.heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let task = self.task, self.linkState.isConnected else { return }
                let gen = self.generation
                self.waitForPong(task) { ok in
                    guard gen == self.generation, !ok else { return }
                    self.handleDrop(reason: "생존 확인 무응답")
                }
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    // MARK: - 1순위 복구 확인

    private func startPrimaryProbe() {
        stopPrimaryProbe()
        guard primaryURL != nil else { return }
        probeTimer = Timer.scheduledTimer(withTimeInterval: Self.primaryProbeInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.probePrimary()
            }
        }
    }

    private func stopPrimaryProbe() {
        probeTimer?.invalidate()
        probeTimer = nil
        probeTask?.cancel(with: .goingAway, reason: nil)
        probeTask = nil
    }

    /// 1순위에 새 연결을 하나 열어 보고, 답이 오면 그 연결로 갈아탑니다.
    private func probePrimary() {
        guard shouldRun, activeRoute == .secondary, probeTask == nil, let url = primaryURL else { return }
        let candidate = session.webSocketTask(with: url)
        probeTask = candidate
        candidate.resume()
        waitForPong(candidate) { [weak self] ok in
            guard let self, self.probeTask === candidate else { return }
            self.probeTask = nil
            guard ok, self.shouldRun, self.activeRoute == .secondary else {
                candidate.cancel(with: .goingAway, reason: nil)
                return
            }
            self.closeMainTask()
            self.generation += 1
            self.task = candidate
            self.didConnect(task: candidate, route: .primary, url: url)
        }
    }

    // MARK: - 정리

    private func closeMainTask() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func teardown() {
        generation += 1
        stopHeartbeat()
        stopPrimaryProbe()
        retryTimer?.invalidate()
        retryTimer = nil
        closeMainTask()
        activeRoute = nil
        connectedURL = nil
    }

    /// ws:// 또는 wss:// 주소만 받습니다. 경로가 없으면 /mobile 을 붙입니다.
    static func parseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              parts.host?.isEmpty == false else {
            return nil
        }
        if parts.path.isEmpty || parts.path == "/" {
            parts.path = "/mobile"
        }
        return parts.url
    }
}
