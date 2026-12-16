import Foundation
import CryptoKit

typealias UsagePushStream = @MainActor (URL, String, @escaping (PassiveUsageReading) -> Void) async throws -> Void

/// The account service can restart sequence numbers on a new stream.
struct UsagePushDecoder {
    let account: String
    private var user: String?
    private var stream: String?
    private var sequence = 0
    private var generated = 0
    private var published = 0

    init(account: String) { self.account = account }

    mutating func decode(_ message: [String: Any], now: Date) throws -> UsageSnapshot? {
        guard message["type"] as? String == "usage.snapshot", let payload = message["payload"] as? [String: Any],
              payload["version"] as? Int == 1, let key = payload["stream_id"] as? String, !key.isEmpty,
              let seq = payload["sequence"] as? Int, seq > 0, let time = payload["generated_at_ms"] as? Int,
              let clients = payload["usage_by_client"] as? [String: Any], let usage = clients["electron"] as? [String: Any],
              usage["account_id"] as? String == account, let owner = usage["user_id"] as? String, !owner.isEmpty,
              user == nil || owner == user, let limits = usage["rate_limit"] as? [String: Any] else {
            throw CodexConnectionError.invalidResponse
        }
        let change = payload["change_published_at_ms"] as? Int
        let captured = Date(timeIntervalSince1970: Double(time) / 1000)
        guard time > generated, (change ?? published) >= published, key != stream || seq > sequence,
              now.timeIntervalSince(captured) <= RolloutUsageReader.maximumAge,
              captured.timeIntervalSince(now) <= 5 else { return nil }

        var windows: [String: Any] = [:]
        for name in ["primary", "secondary"] {
            let value = limits[name + "_window"]
            if value == nil || value is NSNull { continue }
            guard let window = value as? [String: Any], let seconds = window["limit_window_seconds"] as? Int,
                  let used = (window["used_percent"] as? NSNumber)?.doubleValue, used.isFinite, used >= 0,
                  let reset = window["reset_at"] as? Int, reset > 0 else { throw CodexConnectionError.invalidResponse }
            windows[name] = ["used_percent": used, "window_minutes": seconds / 60, "resets_at": reset]
        }
        let (five, week) = UsageDecoder.windows(windows)
        guard five != nil || week != nil else { throw CodexConnectionError.invalidResponse }
        user = owner
        stream = key
        sequence = seq
        generated = time
        published = change ?? published
        return UsageSnapshot(fiveHour: five, weekly: week, capturedAt: min(captured, now), accountID: account, sourceFile: "usage-push")
    }
}

private final class NoPushRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One account, one connection. UsageObserver owns retry and fallback to the CLI.
@MainActor
final class UsagePush {
    private typealias Object = [String: Any]
    private static let topic = "codex-work-usage-push-v1"
    private let home: URL
    private let identity: Data
    private let session: URLSession
    private var decoder: UsagePushDecoder
    private var connected = false
    private var subscribed = false
    private var principal: String?
    private var lastHeartbeat = ContinuousClock.now
    private var renewAt: ContinuousClock.Instant?

    private init(home: URL, account: String) throws {
        guard let identity = try AppServerUsageProvider.authenticationIdentity(home: home) else {
            throw CodexConnectionError.invalidResponse
        }
        self.home = home
        self.identity = identity
        decoder = UsagePushDecoder(account: account)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config, delegate: NoPushRedirect(), delegateQueue: nil)
    }

    static func run(home: URL, account: String, receive: @escaping (PassiveUsageReading) -> Void) async throws {
        let connection = try UsagePush(home: home, account: account)
        defer { connection.session.invalidateAndCancel() }
        try await connection.listen(receive)
    }

    private func request(_ path: String, post: Bool = false) async throws -> Object {
        try Task.checkCancellation()
        let authentication = try PingAuthentication.read(home: home)
        guard authentication.accountID == decoder.account, Data(SHA256.hash(data: authentication.data)) == identity,
              let json = try JSONSerialization.jsonObject(with: authentication.data) as? Object,
              let tokens = json["tokens"] as? Object, let token = tokens["access_token"] as? String, !token.isEmpty else {
            throw CodexConnectionError.invalidResponse
        }
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/" + path)!)
        request.httpMethod = post ? "POST" : "GET"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(authentication.accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let result = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw CodexConnectionError.invalidResponse
        }
        return result
    }

    private func register() async throws {
        let start = ContinuousClock.now
        let result = try await request("codex/notification/subscriptions", post: true)
        guard result["account_id"] as? String == decoder.account, let owner = result["account_user_id"] as? String,
              !owner.isEmpty, principal == nil || principal == owner, let seconds = result["renewal_seconds"] as? Int,
              (60...86400).contains(seconds) else { throw CodexConnectionError.invalidResponse }
        principal = owner
        renewAt = start.advanced(by: .seconds(min(1500, seconds * 5 / 6)))
    }

    static func allowed(_ url: URL) -> Bool {
        guard url.scheme == "wss", let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              url.fragment == nil, (url.port ?? 443) == 443 else { return false }
        return ["chatgpt.com", "openai.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private func listen(_ receive: @escaping (PassiveUsageReading) -> Void) async throws {
        let discovery = try await request("celsius/ws/user")
        guard let address = discovery["websocket_url"] as? String, let url = URL(string: address), Self.allowed(url) else {
            throw CodexConnectionError.invalidResponse
        }
        try Task.checkCancellation()
        // The signed socket URL is self-contained. Never send the HTTP authorization headers to it.
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 1 << 20
        socket.resume()
        try await withTaskCancellationHandler {
            let maintenance = Task {
                do { try await maintain(socket) }
                catch { socket.cancel(with: .goingAway, reason: nil) }
            }
            defer {
                maintenance.cancel()
                socket.cancel(with: .normalClosure, reason: nil)
            }
            try await send(socket, id: 1, command: ["type": "connect", "presence": ["type": "presence", "state": "foreground"]])
            try await send(socket, id: 2, command: ["type": "subscribe", "topic_id": Self.topic])
            while !Task.isCancelled {
                let data: Data
                switch try await socket.receive() {
                case .data(let raw): data = raw
                case .string(let text): data = Data(text.utf8)
                @unknown default: throw CodexConnectionError.invalidResponse
                }
                let frame = try JSONSerialization.jsonObject(with: data)
                if let control = frame as? Object, let type = control["type"] as? String, type != "error" { continue }
                guard let messages = frame as? [Object] else { throw CodexConnectionError.invalidResponse }
                for message in messages {
                    try Task.checkCancellation()
                    if let id = message["id"] as? Int, id != 0 {
                        guard let reply = message["reply"] as? Object else { throw CodexConnectionError.invalidResponse }
                        switch (id, reply["type"] as? String) {
                        case (1, "connect"):
                            connected = true
                            try await heartbeat(socket, id: 3)
                        case (2, "subscribe") where reply["topic_id"] as? String == Self.topic:
                            subscribed = true
                        case (_, "presence"):
                            lastHeartbeat = .now
                            if subscribed && connected && principal == nil { try await register() }
                        default: throw CodexConnectionError.invalidResponse
                        }
                    } else if principal != nil, message["type"] as? String == "message",
                              message["topic_id"] as? String == Self.topic,
                              let payload = message["payload"] as? Object,
                              let snapshot = try decoder.decode(payload, now: Date()) {
                        receive(PassiveUsageReading(snapshot: snapshot, authentication: identity))
                    }
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func send(_ socket: URLSessionWebSocketTask, id: Int, command: Object) async throws {
        let data = try JSONSerialization.data(withJSONObject: [["id": id, "command": command] as Object])
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func heartbeat(_ socket: URLSessionWebSocketTask, id: Int) async throws {
        let metadata: Object = ["codex_usage_push": true, "codex_usage_client": "electron"]
        try await send(socket, id: id, command: ["type": "presence", "state": "foreground", "metadata": metadata])
    }

    private func maintain(_ socket: URLSessionWebSocketTask) async throws {
        let setupDeadline = ContinuousClock.now.advanced(by: .seconds(35))
        var id = 3
        while true {
            let expiry = lastHeartbeat.advanced(by: .seconds(35))
            try await Task.sleep(until: min(ContinuousClock.now.advanced(by: .seconds(10)), expiry, renewAt ?? setupDeadline), clock: .continuous)
            guard ContinuousClock.now < lastHeartbeat.advanced(by: .seconds(35)),
                  principal != nil || ContinuousClock.now < setupDeadline,
                  try AppServerUsageProvider.authenticationIdentity(home: home) == identity else {
                throw CodexConnectionError.ended
            }
            id += 1
            try await heartbeat(socket, id: id)
            if let renewAt, ContinuousClock.now >= renewAt { try await register() }
        }
    }
}
