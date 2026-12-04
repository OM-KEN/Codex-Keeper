import Foundation
import CryptoKit

struct ResumeReceipt: Equatable {
    let threadID: String
    let turnID: String
    let message: String
}

enum ResumeSubmissionChannel { case direct, queue }

protocol ResumeTransport {
    func prepare(_ target: BlockedSession) throws
    func prepareSubmission(_ target: BlockedSession) throws -> ResumeSubmissionChannel
    func submit(_ target: BlockedSession, prompt: String, operationID: String?, update: @escaping (ResumeTransportEvent) -> Void) throws
    func resume(_ target: BlockedSession, prompt: String) throws -> ResumeReceipt
    func cancel()
    var ownsSubmittedTask: Bool { get }
}

extension ResumeTransport {
    func cancel() {}
    var ownsSubmittedTask: Bool { false }
    func prepare(_ target: BlockedSession) throws {}
    func prepareSubmission(_ target: BlockedSession) throws -> ResumeSubmissionChannel { .direct }
    func submit(_ target: BlockedSession, prompt: String, update: @escaping (ResumeTransportEvent) -> Void) throws {
        try submit(target, prompt: prompt, operationID: nil, update: update)
    }
    // Small injected transports may complete synchronously; production channels split preparation and submission.
    func submit(_ target: BlockedSession, prompt: String, operationID: String?, update: @escaping (ResumeTransportEvent) -> Void) throws {
        let receipt = try resume(target, prompt: prompt)
        update(.received(receipt, Date())); update(.responded(receipt.turnID, Date()))
        update(.ended(receipt.turnID, .completed, nil, Date()))
    }
    func resume(_ target: BlockedSession, prompt: String) throws -> ResumeReceipt {
        try prepare(target)
        _ = try prepareSubmission(target)
        let result = ResumeObservationResult()
        try submit(target, prompt: prompt) { result.consume($0, threadID: target.id) }
        return try result.wait()
    }
}

private final class ResumeObservationResult {
    private let condition = NSCondition()
    private var result: Result<ResumeReceipt, Error>?
    func consume(_ event: ResumeTransportEvent, threadID: String) {
        condition.lock(); defer { condition.unlock() }
        guard result == nil else { return }
        switch event {
        case .responded(let turn, _): result = .success(ResumeReceipt(threadID: threadID, turnID: turn, message: L10n.text("已继续")))
        case .notSubmitted(let message): result = .failure(ResumeSubmissionError(mayHaveSubmitted: false, underlying: CodexConnectionError.localizedMessage(message)))
        case .unknown(let message): result = .failure(ResumeSubmissionError(mayHaveSubmitted: true, underlying: CodexConnectionError.localizedMessage(message)))
        case .awaiting: result = .failure(CodexConnectionError.timeout)
        case .ended(_, let terminal, let message, _):
            result = .failure(terminal == .manualRequired ? CodexConnectionError.approvalRequired : CodexConnectionError.localizedMessage(message ?? L10n.text("续跑已停止，请在 Codex 检查原任务")))
        default: break
        }
        condition.broadcast()
    }
    func wait() throws -> ResumeReceipt {
        condition.lock(); defer { condition.unlock() }
        while result == nil { condition.wait() }
        return try result!.get()
    }
}

/// Retains the writer for a direct turn. Queued work stays with the existing owner.
final class AppServerResumeTransport: ResumeTransport {
    private let makeTransport: () throws -> CodexTransport
    private let observationSeconds: TimeInterval
    private let lock = NSLock()
    private var activeClient: CodexTransport?
    private var submitted = false
    private var channel = ResumeSubmissionChannel.direct
    private var stopped = false
    init(makeTransport: @escaping () throws -> CodexTransport = { try AppServerClient() }, observationSeconds: TimeInterval = 60) {
        self.makeTransport = makeTransport; self.observationSeconds = observationSeconds
    }
    var ownsSubmittedTask: Bool { lock.lock(); defer { lock.unlock() }; return channel == .direct && submitted && activeClient != nil }
    func cancel() {
        lock.lock(); stopped = true; let client = activeClient; activeClient = nil; submitted = false; lock.unlock()
        client?.close()
    }
    func prepare(_ target: BlockedSession) throws {
        let client = try makeTransport()
        lock.lock(); activeClient = client; let stopped = stopped; lock.unlock()
        if stopped { client.close(); throw CodexConnectionError.ended }
        do {
            let resumed: [String: Any]
            do { resumed = try client.request("thread/resume", params: ["threadId": target.id, "excludeTurns": true]) }
            catch let error as CodexRPCError where Self.hasActiveWriter(error, target: target) {
                // Earlier queue APIs lack cross-process dispatch or rollout attribution.
                if let version = client.appServerVersion, version < SemanticVersion(tag: "0.151.0")! {
                    throw ResumeQueueError.unavailable("version")
                }
                lock.lock(); channel = .queue; lock.unlock()
                return
            }
            guard let thread = resumed["thread"] as? [String: Any],
                  let threadID = thread["id"] as? String, !threadID.isEmpty else { throw CodexConnectionError.invalidResponse }
            guard threadID == target.id else {
                throw ResumePreflightDiagnostic(stage: .channelPrepare, reasons: [.threadChanged], target: target, checkedAt: Date())
            }
            if let status = thread["status"] as? [String: Any], status["type"] as? String == "active" {
                throw CodexConnectionError.server("原任务已经运行，取消重复续跑")
            }
        } catch { cancel(); throw error }
    }

    private static func hasActiveWriter(_ error: CodexRPCError, target: BlockedSession) -> Bool {
        // A "live local writer" error refers to the temporary server's own process.
        let prefix = "thread "
        let suffix = " already has an active writer"
        guard error.code == -32600, error.message.hasPrefix(prefix), error.message.hasSuffix(suffix),
              let targetID = UUID(uuidString: target.id) else { return false }
        let writerID = error.message.dropFirst(prefix.count).dropLast(suffix.count)
        return UUID(uuidString: String(writerID)) == targetID
    }

    private func requireQueueThread(for target: BlockedSession, client: CodexTransport) throws {
        let result: [String: Any]
        do { result = try client.request("thread/read", params: ["threadId": target.id, "includeTurns": false]) }
        catch { throw ResumeQueueError.preparationFailure("read", error: error) }
        // A different app-server can report notLoaded even while the original writer is active.
        guard let thread = result["thread"] as? [String: Any],
              let id = (thread["id"] as? String).flatMap(UUID.init(uuidString:)),
              id == UUID(uuidString: target.id) else { throw ResumeQueueError.unavailable("identity") }
        if (thread["status"] as? [String: Any])?["type"] as? String == "active" {
            throw CodexConnectionError.server("原任务已经运行，取消重复续跑")
        }
    }

    private func requireEmptyQueue(for target: BlockedSession, client: CodexTransport) throws {
        let result: [String: Any]
        do { result = try client.request("thread/queue/list", params: ["threadId": target.id, "limit": 1]) }
        catch { throw ResumeQueueError.preparationFailure("list", error: error) }
        guard let entries = result["data"] as? [Any], let cursor = result["nextCursor"], cursor is NSNull || cursor is String else {
            throw ResumeQueueError.unavailable("list", error: CodexConnectionError.invalidResponse)
        }
        guard entries.isEmpty, cursor is NSNull else { throw ResumeQueueError.occupied }
    }

    func prepareSubmission(_ target: BlockedSession) throws -> ResumeSubmissionChannel {
        lock.lock(); let client = activeClient; let channel = channel; lock.unlock()
        guard let client else { throw CodexConnectionError.ended }
        do {
            if channel == .queue {
                try requireEmptyQueue(for: target, client: client)
                try requireQueueThread(for: target, client: client)
            }
            return channel
        } catch { cancel(); throw error }
    }

    private func submitQueue(_ target: BlockedSession, prompt: String, operationID: String?, client: CodexTransport,
                             update: @escaping (ResumeTransportEvent) -> Void) throws {
        defer { cancel() }
        guard let operationID, let clientID = UUID(uuidString: operationID) else {
            throw ResumeSubmissionError(mayHaveSubmitted: false, underlying: ResumeQueueError.unavailable("submission_identity"))
        }
        let result: [String: Any]
        do {
            result = try client.request("thread/queue/add", params: ["threadId": target.id, "clientUserMessageId": operationID,
                "input": [["type": "text", "text": prompt, "text_elements": []]]])
        } catch {
            let submission = error as? ResumeSubmissionError
            let underlying = submission?.underlying ?? error
            if submission?.mayHaveSubmitted == false || (underlying as? CodexRPCError)?.code == -32601 {
                throw ResumeSubmissionError(mayHaveSubmitted: false, underlying: ResumeQueueError.unavailable("add", error: underlying))
            }
            throw ResumeSubmissionError(mayHaveSubmitted: true, underlying: underlying)
        }
        guard let queued = result["queuedSubmission"] as? [String: Any],
              let entryID = queued["id"] as? String, !entryID.isEmpty,
              (queued["clientUserMessageId"] as? String).flatMap(UUID.init(uuidString:)) == clientID else {
            throw ResumeSubmissionError(mayHaveSubmitted: true, underlying: CodexConnectionError.invalidResponse)
        }
        update(.queued(entryID: entryID, clientID: operationID, at: Date()))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + observationSeconds) {
            update(.awaiting)
        }
    }

    func submit(_ target: BlockedSession, prompt: String, operationID: String?, update: @escaping (ResumeTransportEvent) -> Void) throws {
        lock.lock(); let client = activeClient; let channel = channel
        let canSubmit = !stopped && !submitted && client != nil
        if canSubmit { submitted = true }; lock.unlock()
        guard let client, canSubmit else { throw ResumeSubmissionError(mayHaveSubmitted: false, underlying: CodexConnectionError.ended) }
        if channel == .queue {
            try submitQueue(target, prompt: prompt, operationID: operationID, client: client, update: update)
            return
        }
        var turnID: String?
        var receivedUptime: TimeInterval?
        do {
            let started = try client.request("turn/start", params: ["threadId": target.id,
                "input": [["type": "text", "text": prompt, "text_elements": []]]])
            guard let turn = started["turn"] as? [String: Any], let id = turn["id"] as? String else { throw CodexConnectionError.invalidResponse }
            turnID = id; receivedUptime = ProcessInfo.processInfo.systemUptime
            update(.received(ResumeReceipt(threadID: target.id, turnID: id, message: L10n.text("已接收")), Date()))
        } catch {
            if let error = error as? ResumeSubmissionError, !error.mayHaveSubmitted { cancel(); throw error }
            update(.unknown(CodexConnectionError.diagnosticDescription(for: error)))
        }
        let initialTurn = turnID; let initialUptime = receivedUptime
        let submissionRequestID = client.lastSubmissionRequestID
        DispatchQueue.global(qos: .utility).async { [self] in
            var turnID = initialTurn; var receivedUptime = initialUptime
            var responded = false; var awaiting = false; var manual = false
            var interruptedRequests = Set<String>()
            var deferredResponses: [String: Date] = [:]
            var deferredTerminals: [String: [String: Any]] = [:]
            var deferredRequests: [String: [[String: Any]]] = [:]
            var replay: [[String: Any]] = []
            while true {
                lock.lock(); let stopped = stopped; lock.unlock()
                if stopped { return }
                if !responded, !awaiting, let began = receivedUptime,
                   ProcessInfo.processInfo.systemUptime - began >= observationSeconds { awaiting = true; update(.awaiting) }
                let message: [String: Any]
                do { message = replay.isEmpty ? try client.nextMessage(timeout: min(1, max(0.01, observationSeconds))) : replay.removeFirst() }
                catch CodexConnectionError.timeout { continue }
                catch CodexConnectionError.ended {
                    cancel(); update(.ended(turnID, .disconnected, L10n.text("正在确认中"), Date())); return
                } catch { if !awaiting { awaiting = true; update(.unknown(CodexConnectionError.diagnosticDescription(for: error))) }; Thread.sleep(forTimeInterval: 0.25); continue }
                // A late RPC reply still belongs to the only content request on this connection.
                if turnID == nil, message["method"] == nil, let submissionRequestID, message["id"] as? Int == submissionRequestID,
                   let result = message["result"] as? [String: Any], let turn = result["turn"] as? [String: Any], let id = turn["id"] as? String {
                    turnID = id; receivedUptime = ProcessInfo.processInfo.systemUptime
                    update(.received(ResumeReceipt(threadID: target.id, turnID: id, message: L10n.text("已接收")), Date()))
                    if let at = deferredResponses[id] { responded = true; update(.responded(id, at)) }
                    replay = deferredRequests[id] ?? []
                    if let terminal = deferredTerminals[id] { replay.append(terminal) }
                    deferredResponses.removeAll(); deferredTerminals.removeAll(); deferredRequests.removeAll()
                    continue
                }
                if turnID == nil, message["method"] == nil, let submissionRequestID, message["id"] as? Int == submissionRequestID,
                   let error = message["error"] as? [String: Any] {
                    cancel(); update(.notSubmitted(CodexConnectionError.diagnosticDescription(for: CodexConnectionError.server(error["message"] as? String ?? "Codex 请求失败")))); return
                }
                guard let method = message["method"] as? String, let params = message["params"] as? [String: Any],
                      (params["threadId"] ?? params["thread_id"]) as? String == target.id else { continue }
                let turn = params["turn"] as? [String: Any]
                let eventTurn = (params["turnId"] ?? params["turn_id"] ?? turn?["id"]) as? String
                if turnID == nil, let candidate = eventTurn {
                    if ResumeModelActivity.appServer(method: method, params: params), deferredResponses[candidate] == nil { deferredResponses[candidate] = Date() }
                    if method == "turn/completed" { deferredTerminals[candidate] = message }
                    if message["id"] != nil, ResumeModelActivity.manualRequest(method) {
                        // Only routing/type evidence is retained; request body and model text are not saved.
                        deferredRequests[candidate, default: []].append(["id": message["id"]!, "method": method,
                            "params": ["threadId": target.id, "turnId": candidate]])
                    }
                    continue
                }
                guard let id = turnID, eventTurn == id else { continue }
                if message["id"] != nil {
                    if ResumeModelActivity.manualRequest(method), interruptedRequests.insert(String(describing: message["id"]!)).inserted {
                        manual = true; update(.manualRequested)
                        // The same consumer performs the interrupt and continues until actual terminal evidence.
                        _ = try? client.request("turn/interrupt", params: ["threadId": target.id, "turnId": id])
                    } else if !awaiting { awaiting = true; update(.awaiting) }
                    continue
                }
                if !responded, ResumeModelActivity.appServer(method: method, params: params) {
                    responded = true; update(.responded(id, Date()))
                }
                if method == "error", (params["willRetry"] ?? params["will_retry"]) as? Bool == true { continue }
                if method == "turn/completed", let turn, let status = turn["status"] as? String {
                    let error = turn["error"].flatMap { $0 is NSNull ? nil : String(describing: $0) }
                    let terminal: ResumeTerminal = manual ? .manualRequired : ResumeModelActivity.quotaError(error ?? "") ? .quotaStopped :
                        error != nil ? .failed : status == "completed" ? .completed : status == "interrupted" ? .aborted : .failed
                    cancel()
                    update(.ended(id, terminal, error, Date())); return
                }
            }
        }
    }
}

enum WorkspaceGuard {
    static var reminder: String { L10n.text("Codex 额度已恢复，期间项目文件可能发生了变化。请先核对当前任务涉及的项目文件和进度，再继续该任务。") }

    static func resumePrompt(_ body: String, before: String?, after: String?, reminderEnabled: Bool) -> String {
        guard reminderEnabled else { return body }
        if let before, before == after { return body }
        return reminder + "\n\n" + body
    }

    static func fingerprint(cwd: String) -> String? {
        let root = URL(fileURLWithPath: cwd)
        guard cwd.hasPrefix("/"), let enumerator = FileManager.default.enumerator(at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey], options: []) else { return nil }
        var records: [String] = []
        for case let url as URL in enumerator {
            if [".git", "node_modules", ".build", "build", "DerivedData"].contains(url.lastPathComponent) { enumerator.skipDescendants(); continue }
            guard records.count < 20000, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else { return nil }
            if values.isRegularFile == true {
                records.append("\(url.path):\(values.fileSize ?? 0):\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
        }
        var gitDirectory = root.appendingPathComponent(".git")
        if let pointer = try? String(contentsOf: gitDirectory, encoding: .utf8), pointer.hasPrefix("gitdir:") {
            let path = pointer.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
            gitDirectory = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
        }
        for path in ["HEAD", "index", "packed-refs"] {
            if let data = try? Data(contentsOf: gitDirectory.appendingPathComponent(path)) { records.append("git/\(path):\(SHA256.hash(data: data))") }
        }
        if let head = try? String(contentsOf: gitDirectory.appendingPathComponent("HEAD"), encoding: .utf8), head.hasPrefix("ref: ") {
            let ref = head.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            var commonDirectory = gitDirectory
            if let common = try? String(contentsOf: gitDirectory.appendingPathComponent("commondir"), encoding: .utf8) {
                commonDirectory = URL(fileURLWithPath: common.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: gitDirectory).standardizedFileURL
            }
            if let packed = try? Data(contentsOf: commonDirectory.appendingPathComponent("packed-refs")) { records.append("common-refs:\(SHA256.hash(data: packed))") }
            if let data = try? Data(contentsOf: commonDirectory.appendingPathComponent(ref)) { records.append("ref:\(SHA256.hash(data: data))") }
        }
        return SHA256.hash(data: Data(records.sorted().joined(separator: "\n").utf8)).description
    }
}

struct ResumePreflight {
    let usage: UsageSnapshot
    let session: SessionActivity

    static func sessionBlockers(target: BlockedSession, session: SessionActivity?, stage: ResumePreflightDiagnostic.Stage) -> [ResumePreflightReason] {
        var reasons: [ResumePreflightReason] = []
        if stage == .sessionCheck, target.fileURL.pathComponents.contains("archived_sessions") { reasons.append(.archived) }
        guard var session else { return reasons + [.sessionUnreadable] }
        if session.id != target.id { reasons.append(.threadChanged) }
        if stage == .sessionCheck, session.isSubagent { reasons.append(.subagent) }
        // Interpret raw rollout activity relative to the pause. The fresh scan in read() still verifies the stop.
        if let turn = target.stoppedTurnID, turn == session.currentTurnID {
            session.applyQuotaStop(QuotaStop(threadID: target.id, at: target.blockedAt, turnID: turn))
        }
        if (session.lastUserMessageAt ?? .distantPast) > target.blockedAt { reasons.append(.userInputAfterPause) }
        if (session.lastTaskStartedAt ?? .distantPast) > target.blockedAt { reasons.append(.taskStartedAfterPause) }
        if (session.lastAbortedAt ?? .distantPast) > target.blockedAt { reasons.append(.taskAbortedAfterPause) }
        if (session.lastAssistantMessageAt ?? .distantPast) > target.blockedAt { reasons.append(.modelResponseAfterPause) }
        if session.taskRunning { reasons.append(.taskRunning) }
        return reasons
    }

    static func quotaBlockers(target: BlockedSession, usage: UsageSnapshot, accountID: String?, now: Date, manual: Bool) -> [ResumePreflightReason] {
        var reasons: [ResumePreflightReason] = []
        let accountKnown = accountID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let observedKnown = usage.accountID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if !accountKnown || usage.accountID != accountID {
            reasons.append(accountKnown && observedKnown && usage.isFresh(at: now) ? .accountChanged : .accountUnconfirmed)
        }
        if !usage.isFresh(at: now) { reasons.append(.usageNotFresh) }
        if usage.capturedAt <= target.blockedAt { reasons.append(.usageBeforePause) }
        if usage.fiveHour == nil && usage.weekly == nil { reasons.append(.quotaMissing) }
        if target.fiveHourResetAt != nil && usage.fiveHour == nil { reasons.append(.fiveHourMissing) }
        if target.weeklyResetAt != nil && usage.weekly == nil { reasons.append(.weeklyMissing) }
        if !((usage.fiveHour?.usedPercent ?? 0) < 100) { reasons.append(.fiveHourExhausted) }
        if !((usage.weekly?.usedPercent ?? 0) < 100) { reasons.append(.weeklyExhausted) }
        if !manual, target.retryQuota?.provesRecovery(usage, after: target.blockedAt) == false { reasons.append(.recoveryUnconfirmed) }
        return reasons
    }

    static func read(target: BlockedSession, provider: UsageProvider, codexHome: URL = CodexEnvironment.home, worker: SessionScanWorker? = nil, now: () -> Date = Date.init) throws -> ResumePreflight {
        let original = SessionWatcher.parse(url: target.fileURL, mtime: now())
        let reasons = sessionBlockers(target: target, session: original, stage: .sessionCheck)
        if !reasons.isEmpty { throw ResumePreflightDiagnostic(stage: .sessionCheck, reasons: reasons, target: target, checkedAt: now()) }
        let usage: UsageSnapshot
        let started = ProcessInfo.processInfo.systemUptime
        do { usage = try provider.read() }
        catch { throw ResumePreflightDiagnostic(stage: .usageRead, reasons: [.preparationFailed], target: target, checkedAt: now(),
            failure: UsageReadFailure.describe(error, elapsed: ProcessInfo.processInfo.systemUptime - started)) }
        let session: SessionActivity?
        do { session = try SessionWatcher.freshSessions(codexHome: codexHome, watchedIDs: [target.id], worker: worker).first { $0.id == target.id } }
        catch { throw ResumePreflightDiagnostic(stage: .sessionScan, reasons: [.sessionScanFailed], target: target, checkedAt: now(), usage: usage,
            failure: UsageReadFailure.describe(error, elapsed: ProcessInfo.processInfo.systemUptime - started)) }
        guard let session, target.identityUncertain != false || session.currentRolloutVerified,
              BlockedSessionDetector.detect(in: [session]).contains(where: { target.matchesPause($0) }) else {
            throw ResumePreflightDiagnostic(stage: .pauseCheck, reasons: [.pauseChanged], target: target, checkedAt: now(), usage: usage)
        }
        return ResumePreflight(usage: usage, session: session)
    }
}
