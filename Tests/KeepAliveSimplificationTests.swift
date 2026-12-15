import Foundation
import SQLite3

func checkTimelineResumeHistory(_ check: (Bool, String) -> Void) {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    func at(_ hour: Int, _ minute: Int = 0, _ second: Double = 0) -> Date {
        calendar.date(byAdding: .minute, value: hour * 60 + minute, to: today)!.addingTimeInterval(second)
    }
    let account = "timeline-resume-account"
    let now = at(14)
    let target = BlockedSession(id: "timeline-resume-task", project: "Test", cwd: "/unused",
        blockedAt: at(7), fiveHourResetAt: nil, weeklyResetAt: nil, fileURL: URL(fileURLWithPath: "/unused/rollout.jsonl"))
    let operation = ResumeOperation(id: "confirmed-resume", batchID: "confirmed-batch", accountID: account, target: target,
        actionAt: at(8, 0, 13.829533), phase: .continued, respondedAt: at(8, 0, 28.962), endedAt: at(8, 7, 59), protectsThread: false)
    let confirmation = ExecutionConfirmation(kind: .resume, actionAt: operation.actionAt, confirmedAt: operation.respondedAt!,
        windowStart: nil, accountID: account, operationID: operation.id)
    let skipped = PingNodeResult(node: at(8), accountID: account, at: at(8, 10, 2), outcome: .skipped)
    let sentPing = PingNodeResult(node: at(13), accountID: account, at: at(13, 0, 30), outcome: .windowActive)
    func initial() -> MenuSummary {
        MenuSummary(timeline: [
            MenuTimelinePoint(date: at(8), time: "08:00", day: "", label: "窗口开始", kind: .keepAliveNotNeeded, solidBefore: false),
            MenuTimelinePoint(date: at(13), time: "13:00", day: "", label: "已保活", kind: .completedKeepAlive, solidBefore: false),
            MenuTimelinePoint(date: at(13, 34), time: "13:34", day: "", label: "已重置", kind: .reset, solidBefore: true),
            MenuTimelinePoint(date: at(18), time: "18:00", day: "", label: "保活", kind: .keepAlive, solidBefore: false)
        ])
    }
    func history(_ operations: [ResumeOperation], confirmations: [ExecutionConfirmation] = [confirmation]) -> MenuSummary {
        var summary = initial()
        summary.applyPingHistory([skipped, sentPing], accountID: account, now: now)
        summary.applyResumeHistory(operations, accountID: account, confirmations: confirmations, now: now)
        return summary
    }
    var summary = history([operation])
    check(summary.timeline.first?.kind == .completedResume && summary.timeline.first?.label == "已继续" &&
        summary.timeline.first?.symbol == "checkmark.circle.fill",
        "a confirmed resume takes precedence over a skipped same-node keepalive when all four slots are occupied")
    check(summary.timeline.first?.operationIDs == [operation.id], "the merged resume retains the exact successful operation association")
    check(summary.timeline.first?.pingResult == nil,
        "a successful resume never takes ownership of a skipped keepalive")
    check(summary.timeline.map(\.date) == [operation.actionAt, at(13), at(13, 34), at(18)] &&
        summary.timeline[1].pingResult?.outcome == .windowActive && summary.timeline[2].kind == .reset && summary.timeline[3].kind == .keepAlive,
        "merging resume history preserves the independent sent keepalive, reset, next action and four-node limit")
    summary.applyResumeHistory([operation], accountID: account, now: now)
    check(summary.timeline.first?.operationIDs == [operation.id] && summary.timeline.count == 4,
        "reapplying resume history without confirmations preserves its explicit operation IDs")
    summary.applyPingHistory([skipped, sentPing], accountID: account, now: now)
    check(summary.timeline.first?.kind == .completedResume && summary.timeline.first?.operationIDs == [operation.id] && summary.timeline.count == 4,
        "applying ping history after resume history cannot overwrite the confirmed resume")
    let peer = ResumeOperation(id: "unsent-batch-peer", batchID: operation.batchID, accountID: account, target: target,
        actionAt: at(8, 0, 14), phase: .notSubmitted, protectsThread: false)
    let other = ResumeOperation(id: "other-batch", batchID: "other-batch", accountID: account, target: target,
        actionAt: at(9), phase: .continued, respondedAt: at(9, 0, 10), protectsThread: false)
    var batch = MenuSummary()
    batch.applyResumeHistory([operation, peer, other], accountID: account, now: now)
    check(batch.timeline.first?.operationIDs == [operation.id, peer.id] && batch.timeline.last?.operationIDs == [other.id],
        "the merged node opens the real batch including its unsent peer and excludes another batch")
    var respondedPeer = peer; respondedPeer.phase = .continued; respondedPeer.respondedAt = at(8, 0, 30)
    var repeatedBatch = history([operation, respondedPeer], confirmations: [])
    repeatedBatch.applyPingHistory([skipped, sentPing], accountID: account, now: now)
    repeatedBatch.applyResumeHistory([operation, respondedPeer], accountID: account, now: now)
    check(repeatedBatch.timeline.count == 4 && repeatedBatch.timeline.first?.kind == .completedResume &&
        repeatedBatch.timeline.first?.operationIDs == [operation.id, peer.id],
        "multiple responded tasks in one batch merge once and remain idempotent without log confirmations")
    for invalid in [ResumeOperation(id: operation.id, batchID: operation.batchID, accountID: "other-account", target: target,
            actionAt: operation.actionAt, phase: .continued, respondedAt: operation.respondedAt, protectsThread: false),
        ResumeOperation(id: operation.id, batchID: operation.batchID, accountID: nil, target: target,
            actionAt: operation.actionAt, phase: .continued, respondedAt: operation.respondedAt, protectsThread: false),
        ResumeOperation(id: operation.id, batchID: operation.batchID, accountID: account, target: target,
            actionAt: operation.actionAt, phase: .checking, receivedAt: at(8, 0, 20), endedAt: at(8, 7, 59), protectsThread: false),
        ResumeOperation(id: operation.id, batchID: operation.batchID, accountID: account, target: target,
            actionAt: operation.actionAt, phase: .continued, respondedAt: now.addingTimeInterval(1), protectsThread: false),
        ResumeOperation(id: operation.id, batchID: operation.batchID, accountID: account, target: target,
            actionAt: operation.actionAt, phase: .continued, respondedAt: operation.actionAt.addingTimeInterval(-1), protectsThread: false)] {
        let unconfirmed = history([invalid])
        check(unconfirmed.timeline.first?.kind == .pingRecord && unconfirmed.timeline.first?.operationIDs.isEmpty == true,
            "another account, missing identity or unconfirmed/invalid response cannot upgrade a skipped node: \(invalid.accountID ?? "nil") \(invalid.respondedAt?.description ?? "no response")")
    }
    var distant = operation; distant.actionAt = at(8).addingTimeInterval(ScheduleEngine.alignmentTolerance + 1)
    distant.respondedAt = distant.actionAt.addingTimeInterval(1)
    check(history([distant], confirmations: []).timeline.first?.date == distant.actionAt,
        "a full timeline prioritizes the real response over a skipped keepalive regardless of proximity")
    var aligned = operation; aligned.actionAt = at(8).addingTimeInterval(ScheduleEngine.alignmentTolerance)
    aligned.respondedAt = aligned.actionAt.addingTimeInterval(1)
    check(history([aligned], confirmations: []).timeline.first?.date == aligned.actionAt,
        "a response at three minutes keeps its own submission time")
    var previousDay = operation
    previousDay.actionAt = calendar.date(byAdding: .day, value: -1, to: operation.actionAt)!
    previousDay.respondedAt = calendar.date(byAdding: .day, value: -1, to: operation.respondedAt!)!
    check(history([previousDay], confirmations: []).timeline.first?.kind == .pingRecord,
        "a previous-day resume cannot upgrade today's skipped keepalive")
    var midnight = MenuSummary()
    midnight.applyPingHistory([PingNodeResult(node: today, accountID: account, at: today.addingTimeInterval(60), outcome: .skipped)], accountID: account, now: now)
    var yesterday = operation; yesterday.actionAt = today.addingTimeInterval(-1); yesterday.respondedAt = today.addingTimeInterval(1)
    midnight.applyResumeHistory([yesterday], accountID: account, now: now)
    check(midnight.timeline.count == 1 && midnight.timeline.first?.kind == .pingRecord,
        "alignment tolerance cannot merge a prior-day action across local midnight")
    var futureResponse = operation; futureResponse.respondedAt = now.addingTimeInterval(1)
    var noPlan = MenuSummary()
    noPlan.applyResumeHistory([futureResponse], accountID: account, now: now)
    check(!noPlan.timeline.contains { $0.kind == .completedResume },
        "a future response cannot invent successful history even when a timeline slot is available")
    var anonymous = MenuSummary()
    let anonymousOperation = ResumeOperation(id: operation.id, batchID: operation.batchID, accountID: nil, target: target,
        actionAt: operation.actionAt, phase: .continued, respondedAt: operation.respondedAt, protectsThread: false)
    anonymous.applyResumeHistory([anonymousOperation], accountID: nil, now: now)
    check(anonymous.timeline.isEmpty, "missing current and operation account identity cannot claim successful resume history")
    for outcome: PingOutcome in [.newWindow, .windowActive, .windowPending, .failed, .unknown, .notExecuted, .submitted] {
        var independent = initial()
        let ping = PingNodeResult(node: skipped.node, accountID: account, at: skipped.at, outcome: outcome)
        independent.applyPingHistory([ping], accountID: account, now: now)
        independent.applyResumeHistory([operation], accountID: account, confirmations: [confirmation], now: now)
        check(independent.timeline.first?.kind == .pingRecord && independent.timeline.first?.pingResult?.outcome == outcome &&
            independent.timeline.first?.operationIDs.isEmpty == true,
            "an independent \(outcome.rawValue) keepalive result cannot be absorbed by a nearby resume")
    }
    var reverse = MenuSummary(timeline: [MenuTimelinePoint(date: operation.actionAt, time: "08:00", day: "", label: "已继续",
        kind: .completedResume, solidBefore: false, operationIDs: [operation.id])])
    reverse.applyPingHistory([skipped], accountID: account, now: now)
    check(reverse.timeline.count == 2 && reverse.timeline.last?.kind == .completedResume && reverse.timeline.first?.pingResult?.outcome == .skipped,
        "skipped history stays independent from a nearby resume regardless of application order")
    reverse.applyPingHistory([PingNodeResult(node: skipped.node, accountID: account, at: skipped.at, outcome: .windowActive)], accountID: account, now: now)
    check(reverse.timeline.count == 2 && reverse.timeline.contains { $0.kind == .completedResume && $0.operationIDs == [operation.id] } &&
        reverse.timeline.contains { $0.kind == .pingRecord && $0.pingResult?.outcome == .windowActive },
        "a separately sent keepalive remains a separate fact when applied after a confirmed resume")

    var delayed = operation
    delayed.actionAt = at(13, 0, 42)
    delayed.respondedAt = at(13, 2, 54)
    delayed.endedAt = at(13, 34, 12)
    let start = at(13, 4, 4)
    let reset = start.addingTimeInterval(ScheduleEngine.windowDuration)
    let lateSkip = PingNodeResult(node: at(13), accountID: account, at: at(13, 10, 2), outcome: .skipped)
    let delayedConfirmation = ExecutionConfirmation(kind: .resume, actionAt: delayed.actionAt, confirmedAt: delayed.respondedAt!,
        windowStart: nil, accountID: account, operationID: delayed.id)
    let usage = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 3, windowMinutes: 300, resetsAt: reset), weekly: nil,
        capturedAt: now, accountID: account, sourceFile: "app-server")
    let plan = NextAction(mode: .keepAlive, date: reset, decision: .wait(reason: ""), note: "")
    func delayedHistory(_ fact: ExecutionConfirmation, schedule: ScheduleEngine, ping: PingNodeResult?) -> MenuSummary {
        var summary = MenuSummary.build(plan: plan, usage: usage, schedule: schedule, tasks: [], confirmations: [fact], now: now)
        if let ping { summary.applyPingHistory([ping], accountID: account, now: now) }
        summary.applyResumeHistory([delayed], accountID: account, confirmations: [fact], now: now)
        return summary
    }
    let delayedSummary = delayedHistory(delayedConfirmation, schedule: ScheduleEngine(anchorMinutes: 480), ping: lateSkip)
    check(delayedSummary.timeline.map(\.date) == [lateSkip.node, start, reset, at(23)] && delayedSummary.timeline[1].kind == .completedResume &&
        delayedSummary.timeline[1].operationIDs == [delayed.id] && delayedSummary.timeline.first?.pingResult?.outcome == .skipped &&
        delayedSummary.timeline.first?.pingResult?.node == lateSkip.node,
        "an aligned model response follows the actual window while a skipped planning node is separate")
    let withoutSkip = delayedHistory(delayedConfirmation, schedule: ScheduleEngine(anchorMinutes: 660), ping: nil)
    check(withoutSkip.timeline.filter { $0.kind == .completedResume }.map(\.date) == [start],
        "the same delayed resume is shown only once when the window is outside the plan and has no skipped keepalive")
    let sentLate = PingNodeResult(node: lateSkip.node, accountID: account, at: lateSkip.at, outcome: .windowActive)
    let independentPing = delayedHistory(delayedConfirmation, schedule: ScheduleEngine(anchorMinutes: 480), ping: sentLate)
    check(independentPing.timeline.contains { $0.date == lateSkip.node && $0.pingResult?.outcome == .windowActive } &&
        independentPing.timeline.contains { $0.date == start && $0.kind == .completedResume },
        "a separately submitted keepalive remains visible beside a delayed confirmed resume window")
    let beforeWindow = ExecutionConfirmation(kind: .resume, actionAt: delayed.actionAt, confirmedAt: at(13, 0, 50),
        windowStart: nil, accountID: account, operationID: delayed.id)
    check(delayedHistory(beforeWindow, schedule: ScheduleEngine(anchorMinutes: 480), ping: lateSkip).timeline.contains {
        $0.date == start && $0.kind == .keepAliveNotNeeded
    }, "a real window outside both send and response alignment is not attributed to an earlier resume")
}

@MainActor func checkKeepAliveSimplification(_ check: (Bool, String) -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("keeper-keepalive-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID().uuidString
    let sessions = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let current = sessions.appendingPathComponent("rollout-\(id)_\(UUID().uuidString).jsonl")
    let old = sessions.appendingPathComponent("rollout-\(id).jsonl")
    let metadata: [String: Any] = ["type": "session_meta", "payload": ["id": id, "cwd": root.path]]
    var trace = try JSONSerialization.data(withJSONObject: metadata); trace.append(10)
    try trace.write(to: current)
    try Data([0xff]).write(to: old)

    func database(_ name: String, sql: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CodexConnectionError.invalidResponse }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CodexConnectionError.invalidResponse }
        var persist: Int32 = 0
        sqlite3_file_control(db, nil, SQLITE_FCNTL_PERSIST_WAL, &persist)
        return url
    }
    let path = current.path.replacingOccurrences(of: "'", with: "''")
    let state = try database("state_5.sqlite", sql: "CREATE TABLE threads(id TEXT, rollout_path TEXT); INSERT INTO threads VALUES('\(id)', '\(path)')")
    let logs = try database("logs_1.sqlite", sql: "CREATE TABLE logs(id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER, target TEXT, thread_id TEXT, feedback_log_body TEXT)")
    check(!FileManager.default.fileExists(atPath: state.path + "-wal") && !FileManager.default.fileExists(atPath: logs.path + "-wal"),
        "WAL fixtures use normal last-connection cleanup without auxiliary files")
    check((try? SessionScanWorker.currentRolloutIndex(codexHome: root).paths[id]) == current,
        "session index opens a WAL database after its auxiliary files were reclaimed")
    check((try? QuotaErrorLogProvider(databaseURL: logs).read()) != nil,
        "quota stop reader opens a WAL database after its auxiliary files were reclaimed")
    var parsed: [URL] = []
    let worker = SessionScanWorker(codexHome: root, parseRollout: { url, mtime in
        parsed.append(url)
        return SessionWatcher.parse(url: url, mtime: mtime)
    })
    let read = worker.read(watchedIDs: [id], watchedPaths: [old])
    check(read.1 == nil && read.0.count == 1 && !parsed.contains(old),
        "trusted current index excludes a broken replaced rollout before parsing it")
    var writer: OpaquePointer?
    guard sqlite3_open(state.path, &writer) == SQLITE_OK else { throw CodexConnectionError.invalidResponse }
    let latest = root.appendingPathComponent("latest.jsonl")
    let replacement = latest.path.replacingOccurrences(of: "'", with: "''")
    guard sqlite3_exec(writer, "UPDATE threads SET rollout_path='\(replacement)'", nil, nil, nil) == SQLITE_OK else { throw CodexConnectionError.invalidResponse }
    check((try? SessionScanWorker.currentRolloutIndex(codexHome: root).paths[id]) == latest,
        "production current-path reader observes the latest commit in an active WAL")
    sqlite3_close(writer)
    let restricted = try ReadOnlyDatabase(url: state, kind: "state")
    do { _ = try restricted.prepare("DELETE FROM threads"); check(false, "restricted database rejects modifying SQL") }
    catch let failure as CodexDatabaseError { check(failure.code == SQLITE_READONLY && failure.stage == "prepare", "restricted database rejects modifying SQL") }
    let missing = root.appendingPathComponent("missing.sqlite")
    do { _ = try ReadOnlyDatabase(url: missing, kind: "state"); check(false, "restricted database never creates missing user databases") }
    catch { check(!FileManager.default.fileExists(atPath: missing.path), "restricted database never creates missing user databases") }
    let corrupt = root.appendingPathComponent("corrupt-state")
    try FileManager.default.createDirectory(at: corrupt.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    try trace.write(to: corrupt.appendingPathComponent("sessions/rollout-\(id).jsonl"))
    try Data("invalid state database".utf8).write(to: corrupt.appendingPathComponent("state_5.sqlite"))
    let failure = SessionScanWorker(codexHome: corrupt).read(watchedIDs: [id])
    check(failure.1 == L10n.text("无法读取 Codex 本地暂停记录") && failure.2.contains {
        $0.stage == "state_database.prepare" && $0.code == Int(SQLITE_NOTADB) && $0.primaryCode == Int(SQLITE_NOTADB)
    }, "a later missing quota log cannot overwrite the first concrete state database failure and its SQLite codes")

    let schedule = ScheduleEngine(anchorMinutes: 480)
    let node = schedule.nodes()[1]
    let decision = DecisionEngine(schedule: schedule).decide(now: node.addingTimeInterval(5), enabled: true,
        autoResume: false, usage: nil, blocked: [])
    if case .ping = decision { check(true, "unknown quota allows the fixed-node isolated attempt") }
    else { check(false, "unknown quota allows the fixed-node isolated attempt") }

    for unknown in [true, false] {
        let home = root.appendingPathComponent(unknown ? "unknown-quota" : "scan-failure")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("{\"auth_mode\":\"chatgpt\",\"tokens\":{\"account_id\":\"keepalive-tests\",\"access_token\":\"fixture-only\"}}".utf8)
            .write(to: home.appendingPathComponent("auth.json"))
        let support = home.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let runtime = support.appendingPathComponent("pending-runtime.json")
        let damaged = Data("{ unreadable resume choices".utf8)
        try damaged.write(to: runtime)
        let suite = "keeper.keepalive." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.register(defaults: ["enabled": true, "autoResume": true, "dailyAnchorMinutes": 480])
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = schedule.nodes()[1].addingTimeInterval(5)
        let provider = SimplificationUsage(clock: clock, unknown: unknown)
        let transport = SimplificationPing(clock: clock)
        let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("resume-attempts.json"),
            pingTransport: transport, codexHome: home, now: { clock })
        let state = AppState(provider: provider, defaults: defaults, runtimeURL: runtime, codexHome: home,
            execution: execution, startMonitoring: false, now: { clock })
        state.refresh()
        for _ in 0..<100 where state.usage.refreshing || !state.sessions.hasScanned { try await Task.sleep(nanoseconds: 10_000_000) }
        state.recompute()
        try await Task.sleep(nanoseconds: 100_000_000)
        check(transport.calls == 1, "closed-menu background completion permits keepalive despite resume runtime/scan or quota failure: \(unknown)")
        check(provider.modelCalls == 0 && state.nextAction?.date == clock.addingTimeInterval(ScheduleEngine.windowDuration),
            "the completed request's real reset advances the plan without synchronous model discovery: \(unknown)")
        check((try? Data(contentsOf: runtime)) == damaged, "keepalive leaves damaged resume choices intact: \(unknown)")
        state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks()
    }
    try await checkKeepAliveRetry(root.appendingPathComponent("retry"), check)
    try await checkKeepAliveFacts(root.appendingPathComponent("facts"), check)
    try await checkRealKeepAliveWindow(root.appendingPathComponent("real-window"), check)
    checkKeepAlivePlanPreview(check)
    try await checkKeepAliveAnchorChange(root.appendingPathComponent("anchor-change"), check)
    try await checkKeepAliveReadingAfterRestart(root.appendingPathComponent("reading-restart"), check)
    try await checkKeepAliveReadingAfterRestart(root.appendingPathComponent("weekly-reading"), check, weeklyOnly: true)
    try await checkKeepAliveWindowEvidence(root.appendingPathComponent("window-evidence"), check)
    try await checkKeepAliveBoundaryRecheck(root.appendingPathComponent("boundary-recheck"), check)
    try checkPingQuotaFailure(root.appendingPathComponent("quota-failure"), check)
    try checkPingNoticeLifecycle(check, root: root.appendingPathComponent("notice-lifecycle"))
    try await checkKeepAliveHardGates(root.appendingPathComponent("hard-gates"), check)
    try await checkKeepAliveSwitch(root.appendingPathComponent("keepalive-switch"), check)
    try await checkCurrentAuthenticationDisplay(root.appendingPathComponent("authentication-display"), check)
    try checkKeepAlivePreparation(root.appendingPathComponent("preparation"), check)
    try await checkIsolatedPingCompletion(root.appendingPathComponent("pty"), check)
}

@MainActor private func checkRealKeepAliveWindow(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    let account = "real-window-account"
    let home = root.appendingPathComponent("codex")
    try writeKeepAliveAuthentication(home: home, account: account)
    let support = root.appendingPathComponent("support")
    let preferences = "keeper.real-window." + UUID().uuidString
    let defaults = UserDefaults(suiteName: preferences)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: preferences) }
    let day = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 12))!
    let schedule = ScheduleEngine(anchorMinutes: 480)
    let nodes = schedule.nodes(on: day)
    let reset = nodes[1].addingTimeInterval(20)
    var clock = nodes[1]
    func reading(reset: Date, active: Bool, at time: Date, accountID: String? = nil) -> UsageSnapshot {
        UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 0, windowMinutes: 300, resetsAt: reset), weekly: nil,
            capturedAt: time, accountID: accountID ?? account, sourceFile: "app-server", zeroUseWindowActive: active)
    }
    let confirmedAt = nodes[0].addingTimeInterval(180)
    let opened = reading(reset: reset, active: true, at: confirmedAt)
    let events = ExecutionEventLog(url: support.appendingPathComponent("execution-events.jsonl"))
    let first = PingNodeResult(node: nodes[0], accountID: account, at: confirmedAt, outcome: .newWindow)
    try events.record("confirmed", kind: "ping", node: first.node, after: opened, accountID: account, at: first.at, pingResult: first)
    let provider = RecoveryTestUsage(snapshot: opened)
    provider.set(opened, failing: true)
    let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("attempts.json"),
        pingTransport: PendingResultPing(), codexHome: home, now: { clock })
    let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"),
        codexHome: home, execution: execution, startMonitoring: false, now: { clock })
    defer { state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks() }
    var presenter = MenuPresentation()
    _ = presenter.build(plan: NextAction(mode: .keepAlive, date: reset, decision: .wait(reason: ""), note: ""),
        usage: opened, schedule: state.schedule, tasks: [], availableTasks: [], choices: ResumeChoices(), now: confirmedAt)
    func settle() async throws {
        for _ in 0..<200 where state.usage.refreshing || execution.running {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard !state.usage.refreshing, !execution.running else { throw CodexConnectionError.timeout }
        state.recompute(allowExecution: false)
    }
    func refresh() async throws {
        state.usage.refresh()
        try await settle()
    }

    try await refresh()
    check(state.nextAction?.date == reset && !execution.hasAttemptedKeepAlive(node: nodes[1], accountID: account) &&
        !execution.hasAttemptedKeepAlive(node: reset, accountID: account),
        "offline at 13:00 waits for the persisted 13:00:20 service reset even when it was confirmed at 08:03")
    clock = reset
    state.recompute()
    try await settle()
    check(execution.hasAttemptedKeepAlive(node: nodes[1], accountID: account) &&
        execution.lastPingResult?.node == nodes[1],
        "the service reset controls when the request starts and the nominal round is its durable attempt key")
    check(execution.lastPingResult?.historyLabel == "待确认" && state.nextAction?.date == nil,
        "a completed request with no confirmed window stays pending without inventing a next boundary")

    clock = nodes[1].addingTimeInterval(226)
    provider.set(reading(reset: clock.addingTimeInterval(ScheduleEngine.windowDuration), active: false, at: clock, accountID: "other-account"))
    try await refresh()
    check(execution.lastPingResult?.outcome == .windowPending, "another account cannot resolve a pending keepalive window")
    provider.set(reading(reset: clock.addingTimeInterval(ScheduleEngine.windowDuration), active: false, at: clock))
    try await refresh()
    check(execution.lastPingResult?.historyLabel == "未开窗" &&
        events.pingResults().last?.historyLabel == "未开窗" && execution.lastPingResult?.node == nodes[1],
        "a later explicit same-account inactive read persists unopened at the original attempted node")

    let independentStart = Calendar.current.date(bySettingHour: 16, minute: 47, second: 46, of: day)!
    let nextReset = independentStart.addingTimeInterval(ScheduleEngine.windowDuration)
    clock = independentStart.addingTimeInterval(23)
    let independent = reading(reset: nextReset, active: true, at: clock)
    provider.set(independent)
    try await refresh()
    var summary = presenter.build(plan: state.nextAction, usage: independent, schedule: state.schedule, tasks: [],
        availableTasks: [], choices: ResumeChoices(), confirmations: execution.confirmations, now: clock)
    summary.applyPingHistory(execution.pingResults, accountID: account, now: clock)
    check(state.nextAction?.date == nodes[3] && summary.timeline.last?.date == nodes[3] && summary.timeline.last?.kind == .keepAlive,
        "the off-plan 16:47 window keeps 23:00 as the next scheduled keepalive")
    check(summary.badge == "计划外" && summary.headline == "21:47" && summary.action == "额度重置" &&
        summary.timeline.contains { $0.date == nextReset && $0.kind == .reset },
        "the menu highlights the 21:47 off-plan reset separately from the 23:00 keepalive")
    check(summary.timeline.contains { $0.date == independentStart && $0.pingResult == nil } &&
        summary.timeline.filter { $0.date == nodes[1] }.map(\.label) == ["未开窗"],
        "the independent window has its own origin and does not become credit for the earlier keepalive")

    clock = nodes[2]
    state.recompute(allowExecution: false)
    check(!events.pingResults().contains { $0.node == nodes[2] }, "stale quota cannot record a skipped off-plan node")
    let covered = reading(reset: nextReset, active: true, at: clock)
    provider.set(covered)
    try await refresh()
    state.recompute(allowExecution: false)
    let skipped = events.pingResults().filter { $0.node == nodes[2] }
    check(skipped.map(\.historyLabel) == ["无需保活"] && !execution.hasAttemptedKeepAlive(node: nodes[2], accountID: account),
        "a covered 18:00 calendar node records one skip from fresh quota without attempting a send")
    var coveredMenu = presenter.build(plan: state.nextAction, usage: covered, schedule: state.schedule, tasks: [],
        availableTasks: [], choices: ResumeChoices(), confirmations: execution.confirmations, now: clock)
    coveredMenu.applyPingHistory(events.pingResults(), accountID: account, now: clock)
    check(coveredMenu.timeline.contains { $0.date == nodes[2] && $0.label == "无需保活" } && coveredMenu.timeline.last?.date == nodes[3],
        "the recorded off-plan skip remains visible with the next real keepalive on the timeline")
    let restarted = AppState(provider: provider, defaults: defaults, runtimeURL: root.appendingPathComponent("restart/pending-runtime.json"),
        codexHome: home, startMonitoring: false, now: { clock })
    check(restarted.nextAction?.date == nodes[3] && restarted.schedule.currentKeepAliveNode(at: clock) == nil,
        "restarting without fresh quota still skips 18:00 while the off-plan window lasts")
    try writeKeepAliveAuthentication(home: home, account: "other-account")
    restarted.recompute(allowExecution: false)
    check(restarted.schedule.keepAliveResetAt == nil && restarted.schedule.currentKeepAliveNode(at: clock) == nodes[2],
        "changing account discards the other account's stored keepalive window")
    try writeKeepAliveAuthentication(home: home, account: account)

    clock = nextReset
    state.recompute()
    try await settle()
    check(state.nextAction?.date == nodes[3] && !execution.hasAttemptedKeepAlive(node: nextReset, accountID: account),
        "even with stale quota, the off-plan reset does not authorize a keepalive")
    clock = nodes[3]
    state.recompute()
    try await settle()
    check(execution.hasAttemptedKeepAlive(node: nodes[3], accountID: account) && execution.lastPingResult?.node == nodes[3],
        "the next scheduled opportunity can still send after the off-plan window ends")

    let threeMinutesLate = nodes[1].addingTimeInterval(180)
    let shifted = ScheduleEngine(anchorMinutes: 480, keepAliveResetAt: threeMinutesLate)
    check(shifted.currentKeepAliveNode(at: nodes[1]) == nil &&
        shifted.retryOpportunity(at: threeMinutesLate)?.node == nodes[1] &&
        shifted.retryOpportunity(at: threeMinutesLate)?.end == threeMinutesLate.addingTimeInterval(ScheduleEngine.keepAliveTolerance) &&
        shifted.currentKeepAliveNode(at: threeMinutesLate.addingTimeInterval(601)) == nil &&
        shifted.currentNode(at: nodes[1]) == nodes[1] && shifted.currentNode(at: threeMinutesLate.addingTimeInterval(1)) == nil,
        "a late opening shifts keepalive grace without changing the nominal resume round")

    let nextAnchor = Calendar.current.date(byAdding: .day, value: 1, to: nodes[0])!
    let overnightReset = nextAnchor.addingTimeInterval(-300)
    let overnight = ScheduleEngine(anchorMinutes: 480, keepAliveResetAt: overnightReset)
    check(overnight.currentKeepAliveNode(at: overnightReset) == nil &&
        overnight.nextKeepAliveNode(after: overnightReset) == nextAnchor &&
        overnight.currentKeepAliveNode(at: nextAnchor) == nextAnchor,
        "a reset in the overnight protection interval leaves the next daily opening intact")

    let legacyLedger = root.appendingPathComponent("legacy/attempts.json")
    try FileManager.default.createDirectory(at: legacyLedger.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(["ping:\(account):\(reset.timeIntervalSince1970)"]).write(to: legacyLedger)
    let legacy = ExecutionCoordinator(defaults: defaults, ledgerURL: legacyLedger, codexHome: home, now: { threeMinutesLate })
    check(legacy.hasAttemptedKeepAlive(node: nodes[1], accountID: account, schedule: shifted) &&
        !legacy.hasAttemptedKeepAlive(node: nodes[1], accountID: "other-account", schedule: shifted),
        "a 1.2.2 timestamp-only ledger entry protects the same nominal round after its real reset is corrected")
}

private func checkKeepAlivePlanPreview(_ check: (Bool, String) -> Void) {
    let day = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
    let account = "keepalive-preview"
    func menu(reset: Date, now: Date, anchor: Int = 480, onPlan: Bool = true, detection: Date? = nil, confirmed: Bool = true,
              previousReset: Date? = nil) -> MenuSummary {
        let schedule = ScheduleEngine(anchorMinutes: anchor, keepAliveResetAt: reset, keepAliveWindowOnPlan: onPlan)
        let reading = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 46, windowMinutes: 300, resetsAt: reset), weekly: nil,
            capturedAt: now, accountID: account, sourceFile: "app-server")
        let start = reset.addingTimeInterval(-ScheduleEngine.windowDuration)
        let plan = DecisionEngine(schedule: schedule).plan(now: now, enabled: true, autoResume: false,
            usage: reading, blocked: [])
        let confirmations = onPlan && confirmed ? [ExecutionConfirmation(kind: .keepAlive, actionAt: start, confirmedAt: start.addingTimeInterval(10),
            windowStart: start, accountID: account, keepAliveResetAt: reset, keepAliveAnchor: schedule.anchor)] : []
        return MenuSummary.build(plan: plan, usage: reading, schedule: schedule, tasks: [], confirmations: confirmations,
            observedReset: (detection ?? previousReset).map { MenuReset(date: $0, early: detection != nil) }, now: now)
    }
    let nodes = ScheduleEngine(anchorMinutes: 480).nodes(on: day)
    let now = nodes[0].addingTimeInterval(2 * 3600)
    let reset = nodes[1].addingTimeInterval(20)
    let morning = menu(reset: reset, now: now)
    check(morning.timeline.map(\.label) == ["已保活", "保活", "计划", "计划"] &&
        morning.timeline.map(\.date) == [nodes[0].addingTimeInterval(20), reset, nodes[2], nodes[3]],
        "an on-plan 13:00:20 reset retains the two later calendar previews")

    let early = menu(reset: nodes[1].addingTimeInterval(-1), now: now)
    check(early.timeline.filter { $0.kind == .scheduled }.map(\.date) == [nodes[2], nodes[3]],
        "a reset one second before the nominal node does not preview another point for that round")

    let nightNodes = ScheduleEngine(anchorMinutes: 14 * 60).nodes(on: day)
    let overnight = menu(reset: nightNodes[2].addingTimeInterval(20), now: nightNodes[1].addingTimeInterval(2 * 3600), anchor: 14 * 60)
    check(overnight.timeline.filter { $0.kind == .scheduled }.map(\.date) == [nightNodes[3]],
        "a midnight action previews 05:00 from the same schedule cycle")

    let detected = nodes[0].addingTimeInterval(3600)
    let crowded = menu(reset: reset, now: now, detection: detected)
    check(crowded.timeline.count == 4 && crowded.timeline.contains { $0.date == detected && $0.label == "发现重置" } &&
        crowded.timeline.filter { $0.kind == .scheduled }.map(\.date) == [nodes[2]],
        "a detected reset keeps its place ahead of the more distant plan preview")

    let independentReset = nodes[1].addingTimeInterval(120)
    var independent = menu(reset: independentReset, now: now, confirmed: false)
    let failure = PingNodeResult(node: nodes[0], accountID: account, at: nodes[0].addingTimeInterval(20), outcome: .failed)
    independent.applyPingHistory([failure], accountID: account, now: now)
    check(independent.timeline.map(\.label) == ["保活失败", "窗口开始", "保活", "计划"] &&
        independent.timeline.map(\.date) == [nodes[0], nodes[0].addingTimeInterval(120), independentReset, nodes[2]],
        "the most distant calendar preview yields to real keepalive history")

    let laterOpening = nodes[1].addingTimeInterval(120)
    let afterOpening = laterOpening.addingTimeInterval(30)
    var resetHistory = menu(reset: laterOpening.addingTimeInterval(ScheduleEngine.windowDuration), now: afterOpening,
        confirmed: false, previousReset: nodes[1])
    resetHistory.applyPingHistory([PingNodeResult(node: nodes[1], accountID: account, at: afterOpening, outcome: .windowPending)],
        accountID: account, now: afterOpening)
    check(resetHistory.timeline.contains { $0.label == "已重置" && $0.date == nodes[1] } &&
        resetHistory.timeline.contains { $0.label == "待确认" && $0.date == nodes[1] },
        "a late independent opening and a pending ping preserve the actual expiry on the timeline")

    let offPlan = menu(reset: nodes[1].addingTimeInterval(28 * 60), now: now, onPlan: false)
    check(offPlan.action == "额度重置" && offPlan.timeline.last?.date == nodes[2] && !offPlan.timeline.contains { $0.kind == .scheduled },
        "an off-plan window retains its reset and next fixed action without calendar previews")
}

@MainActor private func checkKeepAliveAnchorChange(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    let account = "changed-anchor-account"
    let home = root.appendingPathComponent("codex")
    try writeKeepAliveAuthentication(home: home, account: account)
    let suite = "keeper.changed-anchor." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: suite) }
    let original = ScheduleEngine(anchorMinutes: 480)
    let nodes = original.nodes()
    let laterAnchor = ScheduleEngine(anchorMinutes: 540)
    let now = nodes[2].addingTimeInterval(2 * 3600)
    let support = root.appendingPathComponent("support")
    let events = ExecutionEventLog(url: support.appendingPathComponent("execution-events.jsonl"))
    func opened(reset: Date, at time: Date) -> UsageSnapshot {
        UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 1, windowMinutes: 300, resetsAt: reset), weekly: nil,
            capturedAt: time, accountID: account, sourceFile: "app-server")
    }
    func recordWindow(node: Date, start: Date, anchor: ScheduleEngine.Anchor? = nil) throws -> Date {
        let reset = start.addingTimeInterval(ScheduleEngine.windowDuration)
        let confirmed = start.addingTimeInterval(8)
        try events.record("started", kind: "ping", node: node, accountID: account, at: start.addingTimeInterval(-1))
        try events.record("confirmed", kind: "ping", node: node, after: opened(reset: reset, at: confirmed), accountID: account,
            at: confirmed, pingResult: PingNodeResult(node: node, accountID: account, at: confirmed, outcome: .newWindow), keepAliveAnchor: anchor)
        return reset
    }
    let firstReset = try recordWindow(node: nodes[0], start: nodes[0].addingTimeInterval(8 * 60))
    let secondReset = try recordWindow(node: firstReset, start: firstReset.addingTimeInterval(7 * 60))
    let thirdReset = try recordWindow(node: secondReset, start: secondReset.addingTimeInterval(6 * 60))
    let live = opened(reset: thirdReset, at: now)
    let provider = RecoveryTestUsage(snapshot: live)
    let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("resume-attempts.json"),
        pingTransport: PendingResultPing(), codexHome: home, now: { now })
    let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"),
        codexHome: home, execution: execution, startMonitoring: false, now: { now })
    defer { state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks() }
    check(state.nextAction?.date == thirdReset && state.schedule.keepAliveWindowOnPlan,
        "legacy confirmations retain a verified chain that drifted beyond the nominal grace under the same anchor")

    defaults.set(laterAnchor.anchorMinutes, forKey: "dailyAnchorMinutes")
    state.recompute(allowExecution: false)
    for _ in 0..<200 where state.usage.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
    let menu = MenuSummary.build(plan: state.nextAction, usage: live, schedule: state.schedule, tasks: [],
        confirmations: execution.confirmations, now: now)
    check(state.nextAction?.date == laterAnchor.nodes(on: now)[3] && !state.schedule.keepAliveWindowOnPlan &&
        state.schedule.currentKeepAliveNode(at: thirdReset) == nil && menu.badge == "计划外" && menu.action == "额度重置",
        "an 08:00 chain loses its inherited 23:21 keepalive when the anchor changes to 09:00")

    let restart = root.appendingPathComponent("restart")
    try FileManager.default.createDirectory(at: restart, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: events.url, to: restart.appendingPathComponent("execution-events.jsonl"))
    let reopened = AppState(provider: provider, defaults: defaults, runtimeURL: restart.appendingPathComponent("pending-runtime.json"),
        codexHome: home, startMonitoring: false, now: { now })
    check(reopened.nextAction?.date == laterAnchor.nodes(on: now)[3] && !reopened.schedule.keepAliveWindowOnPlan,
        "restarting with legacy confirmations still uses the newly configured anchor")

    let thirdStart = thirdReset.addingTimeInterval(-ScheduleEngine.windowDuration)
    _ = try recordWindow(node: secondReset, start: thirdStart, anchor: original.anchor)
    let recorded = events.confirmations().last
    check(recorded?.keepAliveAnchor == original.anchor && original.isWindowOnPlan(startingAt: thirdStart, confirmation: recorded, history: []) &&
        !laterAnchor.isWindowOnPlan(startingAt: thirdStart, confirmation: recorded, history: []),
        "new confirmations retain their own anchor without needing earlier log entries")
}

@MainActor private func checkKeepAliveReadingAfterRestart(_ root: URL, _ check: (Bool, String) -> Void, weeklyOnly: Bool = false) async throws {
    let account = "keepalive-reading-restart"
    let home = root.appendingPathComponent("codex")
    try writeKeepAliveAuthentication(home: home, account: account)
    let suite = "keeper.reading-restart." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: suite) }
    let nodes = ScheduleEngine(anchorMinutes: 480).nodes()
    let windowKey = "keepAliveWindowReading"
    defaults.set(try JSONSerialization.data(withJSONObject: ["accountID": account,
        "reset": nodes[1].timeIntervalSinceReferenceDate, "at": nodes[1].addingTimeInterval(-25).timeIntervalSinceReferenceDate]), forKey: windowKey)
    let support = root.appendingPathComponent("support")
    let events = ExecutionEventLog(url: support.appendingPathComponent("execution-events.jsonl"))
    let interrupted = PingNodeResult(node: nodes[1], accountID: account, at: nodes[1].addingTimeInterval(60), outcome: .unknown)
    try events.record("interrupted", kind: "ping", node: interrupted.node, accountID: account, at: interrupted.at, pingResult: interrupted)
    var clock = nodes[2].addingTimeInterval(-300)
    var inactive = UsageSnapshot(fiveHour: weeklyOnly ? nil : QuotaWindow(usedPercent: 0, windowMinutes: 300, resetsAt: clock.addingTimeInterval(18000)),
        weekly: weeklyOnly ? QuotaWindow(usedPercent: 8, windowMinutes: 10080, resetsAt: clock.addingTimeInterval(7 * 86400)) : nil,
        capturedAt: clock, accountID: account, sourceFile: "app-server", zeroUseWindowActive: weeklyOnly ? nil : false)
    let provider = RecoveryTestUsage(snapshot: inactive)
    let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("resume-attempts.json"),
        pingTransport: PendingResultPing(), codexHome: home, now: { clock })
    let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"),
        codexHome: home, execution: execution, startMonitoring: false, now: { clock })
    defer { state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks() }

    check(state.nextAction?.date == nodes[2], "an expired unknown keepalive cannot block the following opportunity")
    state.usage.refresh()
    for _ in 0..<200 where state.usage.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
    check(state.nextAction?.date == nodes[2] && execution.lastPingResult?.outcome == .unknown,
        "a later reliable reading schedules 18:00 without inventing a result for the unknown request: weekly only \(weeklyOnly)")
    let saved = defaults.data(forKey: windowKey)
    clock = clock.addingTimeInterval(61)
    inactive.capturedAt = clock
    inactive.fiveHour?.resetsAt = clock.addingTimeInterval(18000)
    provider.set(inactive)
    state.usage.refresh()
    for _ in 0..<200 where state.usage.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
    check(defaults.data(forKey: windowKey) == saved, "equivalent reads after resolving the wait do not keep rewriting the clock")

    let restart = root.appendingPathComponent("restart")
    try FileManager.default.createDirectory(at: restart, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: events.url, to: restart.appendingPathComponent("execution-events.jsonl"))
    let reopened = AppState(provider: provider, defaults: defaults, runtimeURL: restart.appendingPathComponent("pending-runtime.json"),
        codexHome: home, startMonitoring: false, now: { clock })
    check(!reopened.usage.hasReliableReading && reopened.nextAction?.date == nodes[2] && reopened.schedule.keepAliveResetAt == nodes[1],
        "when restarting offline the newer reading preserves 18:00 and the expired real node")
}

@MainActor private func checkKeepAliveWindowEvidence(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    let account = "window-evidence-account"
    let home = root.appendingPathComponent("codex")
    try writeKeepAliveAuthentication(home: home, account: account)
    let suite = "keeper.window-evidence." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: suite) }
    let nodes = ScheduleEngine(anchorMinutes: 480).nodes()
    let earlierStart = nodes[1].addingTimeInterval(9 * 60)
    let independentStart = nodes[1].addingTimeInterval(11 * 60)
    let officialExpiry = independentStart.addingTimeInterval(ScheduleEngine.windowDuration)
    var clock = independentStart.addingTimeInterval(30)
    func snapshot(start: Date, capturedAt: Date, minutes: Int = 300) -> UsageSnapshot {
        UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 4, windowMinutes: minutes,
            resetsAt: start.addingTimeInterval(Double(minutes) * 60)), weekly: nil, capturedAt: capturedAt,
            accountID: account, sourceFile: "app-server")
    }
    let support = root.appendingPathComponent("support")
    let events = ExecutionEventLog(url: support.appendingPathComponent("execution-events.jsonl"))
    let old = snapshot(start: earlierStart, capturedAt: earlierStart.addingTimeInterval(20))
    try events.record("started", kind: "ping", node: nodes[1], accountID: account, at: earlierStart)
    try events.record("confirmed", kind: "ping", node: nodes[1], after: old, accountID: account, at: clock,
        pingResult: PingNodeResult(node: nodes[1], accountID: account, at: clock, outcome: .newWindow))
    let provider = RecoveryTestUsage(snapshot: snapshot(start: independentStart, capturedAt: clock.addingTimeInterval(-10)))
    let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("attempts.json"),
        pingTransport: PendingResultPing(), codexHome: home, now: { clock })
    let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"),
        codexHome: home, execution: execution, startMonitoring: false, now: { clock })
    defer { state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks() }
    state.usage.refresh()
    for _ in 0..<200 where state.usage.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
    state.recompute(allowExecution: false)
    check(state.schedule.keepAliveResetAt == officialExpiry && state.nextAction?.date == nodes[3],
        "a later independent sample beats a late-written confirmation and cannot inherit its planned opportunity")

    let alternate = snapshot(start: independentStart, capturedAt: clock, minutes: 309)
    try events.record("confirmed", kind: "ping", node: nodes[1], after: alternate, accountID: account, at: clock,
        pingResult: PingNodeResult(node: nodes[1], accountID: account, at: clock, outcome: .windowActive))
    check(events.confirmations().last?.keepAliveResetAt == nil, "a non-300-minute sample can record a valid response without seeding five-hour scheduling")

    let pendingRoot = root.appendingPathComponent("late")
    let pendingEvents = ExecutionEventLog(url: pendingRoot.appendingPathComponent("execution-events.jsonl"))
    let sent = nodes[1].addingTimeInterval(8 * 60)
    let resolved = nodes[2].addingTimeInterval(4 * 60)
    let pending = PingNodeResult(node: nodes[1], accountID: account, at: sent.addingTimeInterval(60), outcome: .windowPending)
    try pendingEvents.record("started", kind: "ping", node: pending.node, accountID: account, at: sent,
        pingResult: PingNodeResult(node: pending.node, accountID: account, at: sent, outcome: .submitted))
    try pendingEvents.record("completed_pending", kind: "ping", node: pending.node, accountID: account, at: pending.at, pingResult: pending)
    clock = resolved
    let late = ExecutionCoordinator(defaults: defaults, ledgerURL: pendingRoot.appendingPathComponent("attempts.json"), codexHome: home, now: { clock })
    let inactive = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 0, windowMinutes: 300, resetsAt: resolved.addingTimeInterval(18000)),
        weekly: nil, capturedAt: resolved, accountID: account, sourceFile: "app-server", zeroUseWindowActive: false)
    late.reconcileKeepAliveWindow(inactive)
    check(late.lastPingResult?.outcome == .windowPending && late.lastPingResult?.submittedAt == sent,
        "late inactive readings cannot resolve expired attempts from an earlier opportunity")
}

@MainActor private func checkKeepAliveBoundaryRecheck(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    let account = "boundary-recheck-account"
    try writeKeepAliveAuthentication(home: root, account: account)
    let suite = "keeper.boundary-recheck." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: suite) }
    let node = ScheduleEngine(anchorMinutes: 480).nodes()[1]
    let reset = node.addingTimeInterval(180)
    var clock = node
    let active = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 5, windowMinutes: 300, resetsAt: reset),
        weekly: nil, capturedAt: clock, accountID: account, sourceFile: "app-server")
    let provider = RecoveryTestUsage(snapshot: active)
    let transport = PreparationGatePing(clock: { clock })
    let support = root.appendingPathComponent("support")
    let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("attempts.json"),
        pingTransport: transport, codexHome: root, now: { clock })
    let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"),
        codexHome: root, execution: execution, startMonitoring: false, now: { clock })
    defer { transport.releasePreparation(); state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks() }
    transport.holdPreparation()
    state.recompute()
    for _ in 0..<200 where transport.preparationCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    state.usage.refresh()
    for _ in 0..<200 where state.usage.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
    transport.releasePreparation()
    for _ in 0..<200 where execution.running { try await Task.sleep(nanoseconds: 10_000_000) }
    check(transport.preparationCount == 1 && transport.count == 0 &&
        state.nextAction?.date == reset && execution.pingResults.isEmpty && !execution.hasAttemptedKeepAlive(node: node, accountID: account),
        "a real reset discovered while preparing revokes the nominal submission without recording a failed attempt")

    clock = reset.addingTimeInterval(1)
    state.recompute()
    for _ in 0..<200 where execution.running { try await Task.sleep(nanoseconds: 10_000_000) }
    state.recompute()
    check(transport.count == 1 && execution.hasAttemptedKeepAlive(node: node, accountID: account),
        "the rechecked real node still sends once within its bounded opportunity")
    clock = node.addingTimeInterval(ScheduleEngine.keepAliveTolerance + 1)
    state.recompute(allowExecution: false)
    check(!execution.pingResults.contains { $0.node == node && $0.outcome == .notExecuted },
        "the round never appears as missed after its real opportunity sent")
}

private func checkPingQuotaFailure(_ root: URL, _ check: (Bool, String) -> Void) throws {
    let sessions = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let file = sessions.appendingPathComponent("rollout-quota.jsonl")
    let thread = UUID().uuidString; let turn = UUID().uuidString
    let failures: [([String: Any], String, String?)] = [
        (["message": "You’ve hit your usage limit.", "codex_error_info": "usage_limit_exceeded"], "quota_exhausted", "usage_limit_exceeded"),
        (["message": "Limit reached", "code": "usage_limit_reached"], "quota_exhausted", "usage_limit_reached"),
        (["message": "You've hit your usage limit."], "quota_exhausted", nil),
        (["message": "Request failed", "code": "server_error"], "request", "server_error"),
        (["message": "model_not_found", "code": "model_not_found"], "model", "model_not_found")
    ]
    for (error, reason, code) in failures {
        let rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": thread]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": turn]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": turn, "error": error]]
        ]
        var trace = Data()
        for row in rows { trace.append(try JSONSerialization.data(withJSONObject: row)); trace.append(10) }
        try trace.write(to: file)
        let receipt = PingReceipt.read(home: root, excluding: [])
        check(receipt.failure?.rawValue == reason && receipt.errorCode == code && !receipt.completed,
            "isolated failure preserves the real quota, request or model cause: \(error)")
        if reason == "quota_exhausted" {
            let diagnostic = PingDiagnostic(elapsedSeconds: 15, warningSeconds: 90, timeoutSeconds: 180,
                reason: receipt.failure ?? .unknown, outcome: "failed", errorCode: receipt.errorCode)
            let result = PingNodeResult(node: Date(), accountID: "quota-account", at: Date(), outcome: .notExecuted,
                diagnostic: diagnostic, detail: L10n.text("保活请求失败，请等待下次保活。"))
            check(result.message.contains("额度不足") && !result.message.contains("请求失败"),
                "missed quota failure uses structured evidence even when an older detail says request failed")
            let log = ExecutionEventLog(url: root.appendingPathComponent("events.jsonl"))
            try log.record("not_executed", kind: "ping", node: result.node, pingResult: result)
            check(log.pingResults().last?.message == result.message,
                "quota failure remains distinct after execution history is reopened")
        }
    }
}

func writeKeepAliveAuthentication(home: URL, account: String, token: String = "fixture-only") throws {
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: ["auth_mode": "chatgpt", "tokens": ["account_id": account, "access_token": token]])
        .write(to: home.appendingPathComponent("auth.json"), options: .atomic)
}

private final class SimplificationUsage: UsageProvider {
    let clock: Date
    var unknown: Bool
    var modelCalls = 0
    var usedPercent: Double = 0
    init(clock: Date, unknown: Bool) { self.clock = clock; self.unknown = unknown }
    func read() throws -> UsageSnapshot {
        if unknown { throw CodexConnectionError.timeout }
        return UsageSnapshot(fiveHour: QuotaWindow(usedPercent: usedPercent, windowMinutes: 300, resetsAt: clock.addingTimeInterval(18000)),
            weekly: nil, capturedAt: clock, accountID: "keepalive-tests", sourceFile: "app-server", zeroUseWindowActive: false)
    }
    func pingModel() throws -> PingModel { modelCalls += 1; throw CodexConnectionError.timeout }
}

@MainActor private func checkCurrentAuthenticationDisplay(_ home: URL, _ check: (Bool, String) -> Void) async throws {
    try writeKeepAliveAuthentication(home: home, account: "keepalive-tests")
    let suite = "keeper.authentication-display." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: suite) }
    let clock = ScheduleEngine(anchorMinutes: 480).nodes()[0].addingTimeInterval(3600)
    let provider = SimplificationUsage(clock: clock, unknown: false)
    let support = home.appendingPathComponent("support")
    let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("attempts.json"),
        pingTransport: SimplificationPing(clock: clock), codexHome: home, now: { clock })
    let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"),
        codexHome: home, execution: execution, startMonitoring: false, now: { clock })
    defer { state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks() }
    state.refresh()
    for _ in 0..<100 where state.usage.refreshing || !state.sessions.hasScanned { try await Task.sleep(nanoseconds: 10_000_000) }
    state.recompute(allowExecution: false)
    var presenter = MenuPresentation()
    func render() -> MenuSummary {
        presenter.build(plan: state.nextAction, usage: state.usage.snapshot, schedule: state.schedule,
            tasks: [], availableTasks: [], choices: state.choices, usageError: state.usage.lastError,
            accountContext: state.authenticatedAccountID, now: clock)
    }
    let original = render()
    provider.unknown = true
    state.usage.refresh()
    for _ in 0..<100 where state.usage.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
    let offline = render()
    check(!original.quotas.isEmpty && offline.quotas.map(\.remaining) == original.quotas.map(\.remaining) && offline.refreshMessage == original.refreshMessage,
        "same-account RPC failure retains the last real quota and its original capture time through AppState")
    try writeKeepAliveAuthentication(home: home, account: "new-authentication-account")
    state.sessions.refresh()
    for _ in 0..<100 {
        state.recompute(allowExecution: false)
        if state.authenticatedAccountID == "new-authentication-account" && !state.usage.refreshing { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    let switched = render()
    check(state.authenticatedAccountID == "new-authentication-account" && state.usage.snapshot == nil && switched.quotas.isEmpty &&
        switched.quotaAccountID != original.quotaAccountID,
        "real local authentication change clears the prior account while the new account RPC continues to fail")
}

@MainActor private func checkKeepAliveHardGates(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    for gate in ["missing-auth", "damaged-ledger", "exhausted"] {
        let home = root.appendingPathComponent(gate)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        if gate != "missing-auth" { try writeKeepAliveAuthentication(home: home, account: "keepalive-tests") }
        let support = home.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let ledger = support.appendingPathComponent("resume-attempts.json")
        let damaged = Data("{ unreadable shared attempt ledger".utf8)
        if gate == "damaged-ledger" { try damaged.write(to: ledger) }
        let suite = "keeper.keepalive-gates." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = ScheduleEngine(anchorMinutes: 480).nodes()[1].addingTimeInterval(10)
        let provider = SimplificationUsage(clock: clock, unknown: false)
        provider.usedPercent = gate == "exhausted" ? 100 : 0
        let transport = SimplificationPing(clock: clock)
        let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: ledger,
            pingTransport: transport, codexHome: home, now: { clock })
        let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"), codexHome: home,
            execution: execution, startMonitoring: false, now: { clock })
        state.usage.refresh()
        for _ in 0..<100 where state.usage.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        state.recompute(); try await Task.sleep(nanoseconds: 30_000_000)
        check(transport.calls == 0, "missing current authentication, unsafe sending ledger and fresh exhaustion remain hard gates: \(gate)")
        if gate == "damaged-ledger" { check((try? Data(contentsOf: ledger)) == damaged, "unsafe shared attempt ledger remains byte-for-byte intact") }
        if gate == "exhausted" {
            provider.usedPercent = 0; state.usage.refresh()
            for _ in 0..<100 where state.usage.refreshing || execution.running { try await Task.sleep(nanoseconds: 10_000_000) }
            check(transport.calls == 1, "fresh quota recovery inside the original opportunity permits exactly one attempt")
        }
        state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks()
    }
}

private final class SimplificationPing: PingTransport {
    var calls = 0
    let clock: Date
    init(clock: Date) { self.clock = clock }
    func ping(before: UsageSnapshot, model: PingModel, provider: UsageProvider) throws -> UsageSnapshot {
        calls += 1
        return UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 1, windowMinutes: 300, resetsAt: clock.addingTimeInterval(18000)),
            weekly: nil, capturedAt: clock, accountID: before.accountID, sourceFile: "app-server")
    }
    func cancel() {}
}

final class PreparationGatePing: PingTransport {
    private let condition = NSCondition()
    private var held = false
    private var preparations = 0
    private var sends = 0
    private var maintenance = 0
    private var cancellations = 0
    private var sendHeld = false
    private let clock: () -> Date
    init(clock: @escaping () -> Date = Date.init) { self.clock = clock }
    var preparationCount: Int { condition.lock(); defer { condition.unlock() }; return preparations }
    var count: Int { condition.lock(); defer { condition.unlock() }; return sends }
    var maintenanceCount: Int { condition.lock(); defer { condition.unlock() }; return maintenance }
    var cancellationCount: Int { condition.lock(); defer { condition.unlock() }; return cancellations }
    func holdPreparation() { condition.lock(); held = true; condition.unlock() }
    func releasePreparation() { condition.lock(); held = false; condition.broadcast(); condition.unlock() }
    func holdSend() { condition.lock(); sendHeld = true; condition.unlock() }
    func releaseSend() { condition.lock(); sendHeld = false; condition.broadcast(); condition.unlock() }
    func maintainPreparation(forceCheck: Bool) { condition.lock(); maintenance += 1; condition.unlock() }
    func prepareForSend() {
        condition.lock(); defer { condition.unlock() }
        preparations += 1
        while held { condition.wait() }
    }
    func ping(before: UsageSnapshot, model: PingModel, provider: UsageProvider) throws -> UsageSnapshot {
        condition.lock(); sends += 1
        while sendHeld { condition.wait() }
        condition.unlock()
        let now = clock()
        return UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 1, windowMinutes: 300, resetsAt: now.addingTimeInterval(18000)),
            weekly: nil, capturedAt: now, accountID: before.accountID, sourceFile: "app-server")
    }
    func cancel() { condition.lock(); cancellations += 1; condition.unlock(); releasePreparation(); releaseSend() }
}

@MainActor private func checkKeepAliveSwitch(_ home: URL, _ check: (Bool, String) -> Void) async throws {
    try writeKeepAliveAuthentication(home: home, account: "keepalive-tests")
    let suite = "keeper.keepalive-switch." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "autoResume": true, "dailyAnchorMinutes": 480])
    defaults.set(false, forKey: "keepAliveEnabled")
    defer { defaults.removePersistentDomain(forName: suite) }
    let schedule = ScheduleEngine(anchorMinutes: 480)
    var clock = schedule.nodes()[1].addingTimeInterval(5)
    let provider = SimplificationUsage(clock: clock, unknown: false)
    let transport = PreparationGatePing(clock: { clock })
    let support = home.appendingPathComponent("support")
    let execution = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: support.appendingPathComponent("attempts.json"),
        pingTransport: transport, codexHome: home, now: { clock })
    let state = AppState(provider: provider, defaults: defaults, runtimeURL: support.appendingPathComponent("pending-runtime.json"),
        codexHome: home, execution: execution, startMonitoring: false, now: { clock })
    defer { transport.releasePreparation(); transport.releaseSend(); state.usage.stop(); state.sessions.stop(); execution.stopOwnedTasks() }
    func settle() async throws {
        for _ in 0..<200 where execution.running || state.usage.refreshing {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    execution.maintainKeepAlive(forceCheck: true)
    execution.ping(schedule: schedule, blockers: { [] })
    try await settle()
    check(transport.count == 0 && transport.maintenanceCount == 0,
        "the independent keepalive preference rejects direct sends and background model preparation")
    state.refresh(); try await settle()
    for _ in 0..<200 where !state.sessions.hasScanned { try await Task.sleep(nanoseconds: 10_000_000) }
    check(state.enabled && state.automaticResumeEnabled && state.usage.hasReliableReading && state.sessions.hasScanned,
        "keepalive disabled preserves the master switch, automatic continuation and live quota/task monitoring")
    check(state.nextAction?.date == nil && state.nextAction?.note == "保活已关闭",
        "an idle keepalive-disabled AppState has no future keepalive action")
    let live = try provider.read()
    let target = BlockedSession(id: UUID().uuidString, project: "switch", cwd: home.path,
        blockedAt: clock.addingTimeInterval(-60), fiveHourResetAt: nil, weeklyResetAt: nil, fileURL: home.appendingPathComponent("task.jsonl"))
    let engine = DecisionEngine(schedule: schedule)
    let continuing = engine.plan(now: clock, enabled: true, keepAliveEnabled: false, autoResume: true,
        usage: live, blocked: [target])
    check(continuing.mode == .resume && continuing.date == clock && continuing.decision == .resume(project: target.project, reason: "计划节点，额度已确认可用"),
        "disabling keepalive still permits scheduled continuation with available quota")
    var later = live; later.capturedAt = clock.addingTimeInterval(300)
    let held = engine.plan(now: later.capturedAt, enabled: true, keepAliveEnabled: false, autoResume: true,
        usage: later, blocked: [target], heldForPlan: true)
    check(held.mode == .resume && held.date == schedule.nodes()[2],
        "shared schedule times still reserve continuation after the current node")
    var presenter = MenuPresentation()
    var menu = presenter.build(plan: state.nextAction, usage: live, schedule: schedule, tasks: [], availableTasks: [],
        choices: state.choices, keepAliveEnabled: false, now: clock)
    let history = PingNodeResult(node: schedule.nodes()[0], accountID: live.accountID, at: schedule.nodes()[0].addingTimeInterval(5), outcome: .windowActive)
    menu.applyPingHistory([history], accountID: live.accountID, now: clock)
    check(menu.headline == "保活已关闭" && !menu.quotas.isEmpty && menu.timeline.count == 1 && menu.timeline.first?.pingResult?.node == history.node && menu.timeline.first?.pingResult?.outcome == history.outcome,
        "keepalive-disabled menus retain real quota and recorded history without a future keepalive node")
    clock = schedule.nodes()[2]
    execution.observeKeepAlive(schedule: schedule, accountID: "keepalive-tests", usage: nil, reason: nil)
    clock = clock.addingTimeInterval(ScheduleEngine.keepAliveTolerance + 1)
    execution.observeKeepAlive(schedule: schedule, accountID: "keepalive-tests", usage: nil, reason: nil)
    check(!execution.pingResults.contains { $0.outcome == .notExecuted },
        "disabled opportunities never create missed keepalive records")

    clock = schedule.nodes()[3].addingTimeInterval(5)
    defaults.set(true, forKey: "keepAliveEnabled"); state.recompute(allowExecution: false)
    check(state.keepAliveEnabled && UserDefaults(suiteName: suite)?.bool(forKey: "keepAliveEnabled") == true,
        "the independent keepalive preference persists without changing auto-resume")
    let previousSends = transport.count
    let previousPreparations = transport.preparationCount
    transport.holdPreparation()
    execution.ping(schedule: schedule, blockers: { [] })
    for _ in 0..<200 where transport.preparationCount == previousPreparations { try await Task.sleep(nanoseconds: 10_000_000) }
    defaults.set(false, forKey: "keepAliveEnabled"); state.recompute(allowExecution: false)
    transport.releasePreparation(); try await settle()
    check(transport.count == previousSends && !execution.hasAttemptedKeepAlive(node: schedule.nodes()[3], accountID: "keepalive-tests"),
        "disabling during asynchronous preparation revokes sending without consuming the node")
    check(execution.lastPingResult?.preflight?.reasons.contains(.keepAliveDisabled) == true,
        "revoked keepalive preparation retains an explicit non-submission diagnostic")
    check(execution.lastPingResult?.needsAttention == false && execution.lastPingResult?.historyLabel == "保活已关闭" && execution.visibleFailure == nil,
        "deliberately disabled preparation stays neutral in history and does not request an error notification")

    defaults.set(true, forKey: "keepAliveEnabled"); state.recompute(allowExecution: false)
    transport.holdSend()
    execution.ping(schedule: schedule, blockers: { [] })
    for _ in 0..<200 where transport.count == previousSends { try await Task.sleep(nanoseconds: 10_000_000) }
    let cancellations = transport.cancellationCount
    defaults.set(false, forKey: "keepAliveEnabled"); state.recompute(allowExecution: false)
    check(execution.running && transport.cancellationCount == cancellations,
        "disabling keepalive preserves an already submitted request and its confirmation work")
    transport.releaseSend(); try await settle()
    check(execution.lastPingResult?.succeeded == true && execution.hasAttemptedKeepAlive(node: schedule.nodes()[3], accountID: "keepalive-tests"),
        "submitted keepalive keeps its real outcome and durable duplicate protection after disabling")
    defaults.removeObject(forKey: "keepAliveEnabled")
    check(state.keepAliveEnabled && state.automaticResumeEnabled,
        "older saved preferences without a keepalive key retain enabled keepalive and automatic continuation")
}

@MainActor func checkPingNoticeLifecycle(_ check: (Bool, String) -> Void, root: URL) throws {
    let suite = "keeper.ping-notice." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: suite) }
    let schedule = ScheduleEngine(anchorMinutes: 480)
    let node = schedule.nodes()[2]
    let missed = PingNodeResult(node: node, accountID: "notice-account", at: node.addingTimeInterval(601),
        outcome: .notExecuted, detail: "额度恢复后按计划保活")
    var clock = node.addingTimeInterval(7200)
    for (name, account, confirmedAt, suppress) in [
        ("later-resume", "notice-account", missed.at.addingTimeInterval(3600), true),
        ("older-resume", "notice-account", missed.at.addingTimeInterval(-60), false),
        ("other-account", "other-account", missed.at.addingTimeInterval(3600), false),
        ("future-resume", "notice-account", clock.addingTimeInterval(60), false)
    ] {
        let support = root.appendingPathComponent(name)
        let events = ExecutionEventLog(url: support.appendingPathComponent("execution-events.jsonl"))
        try events.record("not_executed", kind: "ping", node: node, at: missed.at, pingResult: missed)
        try events.record("startup_confirmed", kind: "resume", node: nil, accountID: account,
            operationID: name, at: confirmedAt)
        let coordinator = ExecutionCoordinator(defaults: defaults, ledgerURL: support.appendingPathComponent("attempts.json"),
            codexHome: root, now: { clock })
        check((coordinator.visibleNotice == nil) == suppress,
            "only a later real same-account response supersedes a missed ping notice: \(name)")
        check(events.pingResults().contains { $0.node == missed.node && $0.outcome == .notExecuted },
            "superseding a current notice preserves the missed opportunity in history: \(name)")
    }
    let support = root.appendingPathComponent("skipped")
    let events = ExecutionEventLog(url: support.appendingPathComponent("execution-events.jsonl"))
    try events.record("not_executed", kind: "ping", node: node, at: missed.at, pingResult: missed)
    let coordinator = ExecutionCoordinator(defaults: defaults, ledgerURL: support.appendingPathComponent("attempts.json"),
        codexHome: root, now: { clock })
    check(coordinator.visibleNotice != nil, "an unresolved missed opportunity initially retains its notice")
    clock = schedule.nodes()[3].addingTimeInterval(10)
    let active = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 26, windowMinutes: 300, resetsAt: clock.addingTimeInterval(5400)),
        weekly: nil, capturedAt: clock, accountID: "notice-account", sourceFile: "app-server")
    coordinator.observeKeepAlive(schedule: schedule, accountID: active.accountID, usage: active, reason: nil)
    clock = clock.addingTimeInterval(601)
    coordinator.observeKeepAlive(schedule: schedule, accountID: active.accountID, usage: nil, reason: nil)
    check(coordinator.lastPingResult?.outcome == .skipped && coordinator.lastFailure == nil &&
        coordinator.visibleNotice == nil && coordinator.visibleFailure == nil,
        "a normal skipped opportunity clears the previous notice before any menu acknowledgement")
    coordinator.acknowledgePingResult()
    check(coordinator.visibleNotice == nil && events.pingResults().contains { $0.outcome == .notExecuted },
        "closing the menu cannot revive an old notice and never deletes its history")
}

@MainActor private func checkKeepAliveFacts(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    try writeKeepAliveAuthentication(home: root, account: "facts-account")
    let suite = "keeper.keepalive-facts." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true, "dailyAnchorMinutes": 480])
    defer { defaults.removePersistentDomain(forName: suite) }
    let schedule = ScheduleEngine(anchorMinutes: 480)
    var clock = schedule.nodes()[1].addingTimeInterval(10)
    var before = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 0, windowMinutes: 300, resetsAt: clock.addingTimeInterval(18000)),
        weekly: nil, capturedAt: clock, accountID: "facts-account", sourceFile: "app-server", zeroUseWindowActive: false)
    var after = before; after.fiveHour?.usedPercent = 1
    check(PingConfirmation.newWindow(before: before, after: after, now: clock, submittedAt: clock), "fresh known inactive before plus a completed valid window can prove a new window")
    check(!PingConfirmation.newWindow(before: before, after: after, now: clock.addingTimeInterval(10),
        submittedAt: clock.addingTimeInterval(5)), "an independent window opened before the isolated turn is not credited as a new window")
    var expired = before
    expired.fiveHour?.usedPercent = 37
    expired.fiveHour?.resetsAt = clock.addingTimeInterval(-1)
    check(expired.activeFiveHourWindow == false && !PingConfirmation.noWindow(expired, now: clock),
        "an expired nonzero window is insufficient evidence for an unopened result")
    var stale = before; stale.capturedAt = clock.addingTimeInterval(-61)
    check(PingConfirmation.accepts(before: stale, after: after, now: clock) && !PingConfirmation.newWindow(before: stale, after: after, now: clock, submittedAt: clock),
        "old before evidence can confirm an effective window without claiming it was newly opened")
    before.zeroUseWindowActive = true
    check(PingConfirmation.accepts(before: before, after: after, now: clock) && !PingConfirmation.newWindow(before: before, after: after, now: clock, submittedAt: clock),
        "completion with an already effective window is valid without a new-window claim")
    before.fiveHour?.usedPercent = 100
    let exhausted = DecisionEngine(schedule: schedule).decide(now: clock, enabled: true, autoResume: false, usage: before, blocked: [])
    if case .wait = exhausted { check(true, "fresh known exhaustion waits inside the fixed opportunity") }
    else { check(false, "fresh known exhaustion waits inside the fixed opportunity") }
    let transport = PreparationGatePing(clock: { clock })
    let ledger = root.appendingPathComponent("support/resume-attempts.json")
    var coordinator: ExecutionCoordinator? = ExecutionCoordinator(provider: SimplificationUsage(clock: clock, unknown: true), defaults: defaults,
        ledgerURL: ledger, pingTransport: transport, codexHome: root, now: { clock })
    coordinator!.ping(schedule: schedule, plannedAccountID: "original-plan-account", recheck: { (schedule, nil) }, blockers: { [] })
    check(!coordinator!.running && transport.preparationCount == 0,
        "an opportunity planned for a different account cannot prepare against the new authentication")
    var wrongAccount = before; wrongAccount.accountID = "old-failed-reading-account"
    coordinator!.ping(schedule: schedule, usage: wrongAccount, blockers: { [] })
    for _ in 0..<100 where coordinator!.running { try await Task.sleep(nanoseconds: 10_000_000) }
    check(transport.count == 1 && coordinator!.lastPingResult?.outcome == .windowActive && coordinator!.lastFailure == nil,
        "unknown quota binds current authentication and records completed effective window rather than newly opened")
    coordinator = nil
    coordinator = ExecutionCoordinator(provider: SimplificationUsage(clock: clock, unknown: true), defaults: defaults,
        ledgerURL: ledger, pingTransport: transport, codexHome: root, now: { clock })
    coordinator!.ping(schedule: schedule, blockers: { [] })
    check(transport.count == 1 && coordinator!.hasAttemptedKeepAlive(node: schedule.nodes()[1], accountID: "facts-account"),
        "restart preserves account/original-node deduplication despite unavailable quota")
    try writeKeepAliveAuthentication(home: root, account: "second-account")
    coordinator!.ping(schedule: schedule, blockers: { [] })
    for _ in 0..<100 where coordinator!.running { try await Task.sleep(nanoseconds: 10_000_000) }
    check(transport.count == 2 && coordinator!.lastPingResult?.accountID == "second-account", "a real current account switch has its own protected original-node intent")
    coordinator = nil

    let interruptedRoot = root.appendingPathComponent("interrupted")
    try FileManager.default.createDirectory(at: interruptedRoot, withIntermediateDirectories: true)
    let key = "ping:second-account:\(schedule.nodes()[1].timeIntervalSince1970)"
    try JSONEncoder().encode([key]).write(to: interruptedRoot.appendingPathComponent("attempts.json"))
    let result = PingNodeResult(node: schedule.nodes()[1], accountID: "second-account", at: clock, outcome: .submitted)
    try ExecutionEventLog(url: interruptedRoot.appendingPathComponent("execution-events.jsonl")).record("started", kind: "ping", node: result.node, pingResult: result)
    let restored = ExecutionCoordinator(provider: SimplificationUsage(clock: clock, unknown: true), defaults: defaults,
        ledgerURL: interruptedRoot.appendingPathComponent("attempts.json"), pingTransport: transport, codexHome: root, now: { clock })
    restored.ping(schedule: schedule, blockers: { [] })
    check(restored.lastPingResult?.outcome == .unknown && restored.visibleNotice != nil && restored.visibleFailure == nil && transport.count == 2,
        "restart after submitted without a terminal result shows unknown and never resends")
    clock = schedule.nodes()[2]
    restored.observeKeepAlive(schedule: schedule, accountID: "second-account", usage: nil, reason: "fixture scan failure")
    clock = clock.addingTimeInterval(601)
    restored.observeKeepAlive(schedule: schedule, accountID: "second-account", usage: after, reason: nil)
    check(restored.lastPingResult?.outcome == .notExecuted && restored.lastPingResult?.detail == "fixture scan failure" && restored.visibleNotice != nil,
        "read recovery after a missed fixed opportunity retains the actual nonexecution reason")
    let log = root.appendingPathComponent("display-events.jsonl")
    let fact = PingNodeResult(node: schedule.nodes()[1], accountID: "facts-account", at: after.capturedAt, outcome: .windowActive)
    try ExecutionEventLog(url: log).record("confirmed", kind: "ping", node: fact.node, before: before, after: after, pingResult: fact)
    check(ExecutionEventLog(url: log).confirmations().first?.windowStart == nil, "an already effective window history never fabricates a new start")
    var menu = MenuSummary()
    menu.applyPingHistory([fact], accountID: "facts-account", now: after.capturedAt)
    check(menu.timeline.first?.pingResult?.outcome == .windowActive && menu.timeline.first?.label == fact.historyLabel,
        "menu history uses the same canonical result fact as execution events and notification text")
    let labels: [(PingOutcome, String)] = [(.newWindow, "已保活"), (.windowActive, "窗口有效"),
        (.windowPending, "待确认"), (.windowNotOpened, "未开窗")]
    for (outcome, label) in labels {
        let result = PingNodeResult(node: fact.node, accountID: fact.accountID, at: fact.at, outcome: outcome)
        var history = MenuSummary()
        history.applyPingHistory([result], accountID: fact.accountID, now: fact.at)
        check(history.timeline.first?.label == label && history.timeline.first?.isHistory == true &&
            history.timeline.first?.pingResult?.message == result.message && result.message != L10n.text("已保活"),
            "keepalive history has a compact label and retains the distinct \(outcome.rawValue) result for details")
    }
    let skippedHistory = PingNodeResult(node: fact.node, accountID: fact.accountID, at: fact.at, outcome: .skipped)
    var skippedMenu = MenuSummary()
    skippedMenu.applyPingHistory([skippedHistory], accountID: fact.accountID, now: fact.at)
    check(skippedMenu.timeline.first?.label == "无需保活" && skippedMenu.timeline.first?.pingResult?.message == L10n.text("已有有效 5 小时窗口"),
        "an existing active window skips sending and displays no keepalive needed with its reason in details")
    for kind: MenuTimelinePoint.Kind in [.completedKeepAlive, .completedResume] {
        let point = MenuTimelinePoint(date: fact.at, time: "13:00", day: "", label: "", kind: kind, solidBefore: false)
        check(point.symbol == "checkmark.circle.fill" && !point.isAction,
            "completed \(kind) history uses the same secondary-colored checkmark")
    }
    for outcome: PingOutcome in [.submitted, .failed, .unknown, .notExecuted] {
        let result = PingNodeResult(node: fact.node, accountID: fact.accountID, at: fact.at, outcome: outcome)
        check(result.historyLabel != "已保活" && !result.succeeded,
            "unconfirmed or unsuccessful \(outcome.rawValue) keeps its actual status")
    }
    let future = schedule.nodes()[3]
    menu.timeline = [MenuTimelinePoint(date: schedule.nodes()[0], time: "08:00", day: "", label: "已保活", kind: .completedKeepAlive, solidBefore: false),
        MenuTimelinePoint(date: schedule.nodes()[1], time: "13:00", day: "", label: "已保活", kind: .completedKeepAlive, solidBefore: false),
        MenuTimelinePoint(date: schedule.nodes()[2], time: "18:00", day: "", label: "重置", kind: .reset, solidBefore: false),
        MenuTimelinePoint(date: future, time: "23:00", day: "", label: "保活", kind: .keepAlive, solidBefore: false)]
    let many = schedule.nodes().prefix(3).map { PingNodeResult(node: $0, accountID: "facts-account", at: $0, outcome: .windowActive) }
    menu.applyPingHistory(many, accountID: "facts-account", now: schedule.nodes()[2].addingTimeInterval(30))
    check(menu.timeline.count == 4 && menu.timeline.contains { $0.date == future && $0.kind == .keepAlive } &&
        menu.timeline.filter { $0.pingResult != nil }.count == 2,
        "canonical ping facts replace represented history without exceeding four timeline nodes or removing the next action")
    let unrelatedStart = schedule.nodes()[2].addingTimeInterval(25)
    let observedAt = unrelatedStart.addingTimeInterval(5)
    let observed = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 2, windowMinutes: 300, resetsAt: unrelatedStart.addingTimeInterval(18000)),
        weekly: nil, capturedAt: observedAt, accountID: "facts-account", sourceFile: "app-server")
    let pendingFact = PingNodeResult(node: schedule.nodes()[2], accountID: "facts-account", at: observedAt, outcome: .windowPending)
    var observedPresenter = MenuPresentation()
    var observedMenu = observedPresenter.build(plan: NextAction(mode: .keepAlive, date: future, decision: .wait(reason: "等待下一可行计划节点"), note: ""),
        usage: observed, schedule: schedule, tasks: [], availableTasks: [], choices: ResumeChoices(), now: observedAt)
    observedMenu.applyPingHistory([pendingFact], accountID: observed.accountID, now: observedAt)
    check(observedMenu.timeline.contains { $0.date == unrelatedStart && $0.kind == .keepAliveNotNeeded } &&
        observedMenu.timeline.first?.pingResult?.outcome == .windowPending && observedMenu.timeline.count <= 4 &&
        observedMenu.timeline.contains { $0.date == future && $0.kind == .keepAlive },
        "a pending result remains separate from a nearby independently observed window origin")
    let pendingLedger = root.appendingPathComponent("neutral/attempts.json")
    let pendingTransport = PendingResultPing()
    let pendingCoordinator = ExecutionCoordinator(provider: SimplificationUsage(clock: clock, unknown: true), defaults: defaults,
        ledgerURL: pendingLedger, pingTransport: pendingTransport, codexHome: root, now: { clock })
    // Return to a live opportunity after checking the prior missed result.
    clock = schedule.nodes()[3].addingTimeInterval(10)
    pendingCoordinator.ping(schedule: schedule, blockers: { [] })
    for _ in 0..<100 where pendingCoordinator.running { try await Task.sleep(nanoseconds: 10_000_000) }
    var presenter = MenuPresentation()
    let plan = DecisionEngine(schedule: schedule).plan(now: clock, enabled: true, autoResume: false, usage: nil, blocked: [])
    let neutral = presenter.build(plan: plan, usage: nil, schedule: schedule, tasks: [], availableTasks: [], choices: ResumeChoices(),
        executionFailure: pendingCoordinator.visibleFailure, executionNotice: pendingCoordinator.visibleNotice, now: clock)
    check(pendingCoordinator.lastPingResult?.outcome == .windowPending && pendingCoordinator.visibleFailure == nil &&
        neutral.note.contains(L10n.text("保活请求已完成，窗口待确认。")) && !neutral.note.contains("失败"),
        "production coordinator and presenter retain completed-pending as a neutral result without a failure prefix")
    pendingCoordinator.acknowledgePingResult()
    check(pendingCoordinator.visibleNotice == nil && pendingCoordinator.lastPingResult?.acknowledgedAt != nil &&
        ExecutionEventLog(url: pendingLedger.deletingLastPathComponent().appendingPathComponent("execution-events.jsonl")).pingResults().last?.outcome == .windowPending,
        "viewing a result clears its current alert while its execution fact remains in durable history")
    var quotaPresenter = MenuPresentation()
    var live = after; live.capturedAt = clock; live.fiveHour?.resetsAt = clock.addingTimeInterval(3600)
    let livePlan = DecisionEngine(schedule: schedule).plan(now: clock, enabled: true, autoResume: false, usage: live, blocked: [])
    let shown = quotaPresenter.build(plan: livePlan, usage: live, schedule: schedule, tasks: [], availableTasks: [], choices: ResumeChoices(), now: clock)
    let differentPlan = NextAction(mode: .keepAlive, date: clock.addingTimeInterval(7200), decision: .wait(reason: "等待下一可行计划节点"), note: "")
    let retained = quotaPresenter.build(plan: differentPlan, usage: nil, schedule: schedule, tasks: [], availableTasks: [], choices: ResumeChoices(),
        usageError: "fixture offline", usageErrorIsTransient: true, now: clock.addingTimeInterval(61))
    check(retained.quotas.map(\.remaining) == shown.quotas.map(\.remaining) && retained.refreshMessage == shown.refreshMessage && retained.isTime,
        "fixed plan changes preserve the last real quota facts and their original sampling time independently")
    let changed = quotaPresenter.build(plan: differentPlan, usage: nil, schedule: schedule, tasks: [], availableTasks: [], choices: ResumeChoices(),
        accountContext: "different-current-authentication", now: clock.addingTimeInterval(62))
    check(changed.isTime && changed.quotas.isEmpty && changed.quotaAccountID != live.accountID,
        "current local authentication changes clear old quota display before a new RPC reading exists")
}

private func checkKeepAlivePreparation(_ root: URL, _ check: (Bool, String) -> Void) throws {
    let auth = root.appendingPathComponent("auth")
    try writeKeepAliveAuthentication(home: auth, account: "cache-account")
    let binary = root.appendingPathComponent("fake-codex")
    let alternate = root.appendingPathComponent("alternate-codex")
    for file in [binary, alternate] {
        try Data("#!/bin/sh\nexit 99\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
    var clock: TimeInterval = 0
    var locations = 0
    var preferred = binary
    let cache = PingPreparation(root: root.appendingPathComponent("isolated"), locate: { locations += 1; return preferred }, uptime: { clock })
    cache.maintain()
    let config = cache.home.appendingPathComponent("config.toml")
    let initial = try config.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    clock = 299; cache.maintain()
    clock = 300; cache.maintain()
    let configuration = try String(contentsOf: config, encoding: .utf8)
    check(configuration.contains("model = \"gpt-6-luna\"") && !configuration.contains("model_reasoning_effort"),
        "isolated background preparation uses Luna with CLI default reasoning")
    check(locations == 1,
        "five-minute unchanged metadata checks launch no CLI, network discovery or new locator scan")
    check(try config.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == initial,
        "unchanged preparation does not rewrite the isolated configuration")
    try writeKeepAliveAuthentication(home: auth, account: "cache-account", token: "rotated-token")
    clock = 600; cache.maintain()
    check(locations == 1, "token refresh does not change local CLI preparation")
    try writeKeepAliveAuthentication(home: auth, account: "new-cache-account")
    clock = 900; cache.maintain()
    check(locations == 1, "account change does not require model discovery")
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: binary.path)
    clock = 1200; cache.maintain()
    check(locations == 2, "CLI file/version metadata change relocates the binary")
    cache.invalidate(); cache.maintain()
    check(locations == 2, "configuration invalidation does not relocate the CLI")
    preferred = alternate; cache.invalidate(relocate: true); cache.maintain(forceCheck: true)
    check(try cache.prepareForSend() == alternate, "explicit fallback-path changes relocate even while the previous executable still exists")
    try FileManager.default.removeItem(at: config)
    _ = try cache.prepareForSend()
    check(FileManager.default.fileExists(atPath: config.path), "missing isolated config is rebuilt before submission without querying a model")
    let client = CapabilityCacheTransport()
    var identity = Data("token-a".utf8)
    var account = "account-a"
    var uptime: TimeInterval = 0
    let shared = AppServerUsageProvider(makeTransport: { client }, contextIdentity: { identity }, accountIdentity: { account }, uptime: { uptime })
    _ = try shared.pingModel()
    identity = Data("refreshed-token-a".utf8)
    _ = try shared.read(); _ = try shared.pingModel()
    check(client.models == 1, "quota connection renewal for the same stable account preserves its discovered model capability")
    client.readFailure = .ended
    _ = try? shared.read()
    uptime = 21; identity = Data("token-b".utf8); account = "account-b"
    client.account = account; client.readFailure = nil; client.effort = "medium"
    _ = try shared.read()
    let newModel = try shared.pingModel()
    check(client.models == 2 && newModel.reasoningEffort == "medium",
        "new quota transport identity cannot make old-account model capabilities look current after a fatal connection error")
}

@MainActor private func checkIsolatedPingCompletion(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    let auth = root.appendingPathComponent("auth")
    try writeKeepAliveAuthentication(home: auth, account: "pty-account")
    let binary = root.appendingPathComponent("fake-tui")
    let thread = UUID().uuidString; let turn = UUID().uuidString
    let script = """
    #!/usr/bin/python3
    import os,pathlib,json,time
    home=pathlib.Path(os.environ['CODEX_HOME'])
    directory=home/'sessions'; directory.mkdir(exist_ok=True)
    rows=[{'type':'session_meta','payload':{'id':'\(thread)'}},{'payload':{'type':'task_started','turn_id':'\(turn)'}},{'payload':{'role':'assistant','content':[{'text':'OK'}]}},{'payload':{'type':'task_complete','turn_id':'\(turn)'}}]
    (directory/'rollout-test.jsonl').write_text(chr(10).join(json.dumps(x) for x in rows))
    (home/'launch-count').open('a').write('1')
    time.sleep(5)
    """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let isolated = root.appendingPathComponent("isolated")
    let home = isolated.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    for name in ["state_5.sqlite", "logs_1.sqlite"] { try Data("invalid sqlite fixture".utf8).write(to: home.appendingPathComponent(name)) }
    let before = UsageSnapshot(fiveHour: nil, weekly: nil, capturedAt: .distantPast, accountID: "pty-account", sourceFile: "")
    var reads = 0
    let provider = IsolatedConfirmationUsage {
        reads += 1
        if reads == 1 {
            try Data([0xff]).write(to: home.appendingPathComponent("sessions/rollout-test.jsonl"))
            throw CodexConnectionError.timeout
        }
        let now = Date()
        return UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 1, windowMinutes: 300, resetsAt: now.addingTimeInterval(18000)),
            weekly: nil, capturedAt: now, accountID: "pty-account", sourceFile: "app-server")
    }
    let timing = PingTiming(warning: 0.1, timeout: 2.5, pollInterval: 0.03)
    let transport = PTYPingTransport(codexHome: auth, supportRoot: isolated, binary: binary, timing: timing)
    try transport.prepareForSend()
    let result = try transport.perform(before: before, model: transport.preparedModel, provider: provider, progress: { _ in })
    check(result.diagnostic.taskCompleted && result.diagnostic.windowConfirmed && reads == 2,
        "isolated completion survives a quota retry without reparsing its now-unreadable completed rollout")
    check(!FileManager.default.fileExists(atPath: home.appendingPathComponent("state_5.sqlite-wal").path) &&
        !FileManager.default.fileExists(atPath: home.appendingPathComponent("logs_1.sqlite-wal").path),
        "invalid diagnostic databases do not affect this ping or acquire auxiliary files")
    let pendingRoot = root.appendingPathComponent("pending")
    let pendingTransport = PTYPingTransport(codexHome: auth, supportRoot: pendingRoot, binary: binary, timing: timing)
    try pendingTransport.prepareForSend()
    var warnings: [PingDiagnostic] = []
    let pending = try pendingTransport.perform(before: before, model: pendingTransport.preparedModel,
        provider: IsolatedConfirmationUsage { throw CodexConnectionError.timeout }, progress: { warnings.append($0) })
    check(pending.after == nil && pending.diagnostic.taskCompleted && pending.diagnostic.outcome == "completed_pending" &&
        pending.diagnostic.elapsedSeconds >= timing.timeout && warnings.contains(where: { $0.elapsedSeconds >= timing.warning && $0.outcome == "waiting" }),
        "completed request with persistent quota failure keeps warning/confirmation deadlines and ends as completed pending")
    let unopened = PTYPingTransport(codexHome: auth, supportRoot: root.appendingPathComponent("unopened"), binary: binary, timing: timing)
    try unopened.prepareForSend()
    let unopenedResult = try unopened.perform(before: before, model: unopened.preparedModel, provider: IsolatedConfirmationUsage {
        let now = Date()
        return UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 0, windowMinutes: 300, resetsAt: now.addingTimeInterval(18000)),
            weekly: nil, capturedAt: now, accountID: before.accountID, sourceFile: "app-server", zeroUseWindowActive: false)
    }, progress: { _ in })
    check(unopenedResult.after?.activeFiveHourWindow == false && unopenedResult.diagnostic.taskCompleted &&
        !unopenedResult.diagnostic.windowConfirmed && unopenedResult.diagnostic.outcome == "window_not_opened",
        "a completed isolated request with an explicit inactive read preserves unopened evidence instead of marking it pending")
    let canceledRoot = root.appendingPathComponent("cancelled")
    let canceled = PTYPingTransport(codexHome: auth, supportRoot: canceledRoot, binary: binary, timing: timing)
    try canceled.prepareForSend(); canceled.cancel()
    do {
        _ = try canceled.perform(before: before, model: canceled.preparedModel, provider: provider, progress: { _ in })
        check(false, "cancellation between durable intent and process launch cannot be reset by perform")
    } catch let failure as PingSubmissionError {
        check((failure.underlying as? PingFailure)?.diagnostic.reason == .cancelled &&
            !FileManager.default.fileExists(atPath: canceledRoot.appendingPathComponent("home/launch-count").path),
            "cancellation between durable intent and process launch cannot be reset by perform")
    }
    let invalidTransport = PTYPingTransport(codexHome: auth, supportRoot: root.appendingPathComponent("invalid-read"), binary: binary, timing: timing)
    try invalidTransport.prepareForSend()
    let invalid = try invalidTransport.perform(before: before, model: invalidTransport.preparedModel,
        provider: IsolatedConfirmationUsage { throw CodexConnectionError.invalidResponse }, progress: { _ in })
    check(invalid.after == nil && invalid.diagnostic.taskCompleted && invalid.diagnostic.outcome == "completed_pending" &&
        invalid.diagnostic.reason == .quotaRead && invalid.diagnostic.quotaReadFailure?.reason == "invalid_response" && invalid.diagnostic.elapsedSeconds < timing.timeout,
        "nonretryable quota decoding failure preserves a completed request and reports pending window immediately")
    let quotaScript = script.replacingOccurrences(of: "'type':'task_complete','turn_id':'\(turn)'",
        with: "'type':'task_complete','turn_id':'\(turn)','error':{'message':'Limit reached','codex_error_info':'usage_limit_exceeded'}")
    try quotaScript.write(to: binary, atomically: true, encoding: .utf8)
    let quotaRoot = root.appendingPathComponent("quota-exhausted")
    let quotaTransport = PTYPingTransport(codexHome: auth, supportRoot: quotaRoot.appendingPathComponent("ping"), binary: binary, timing: timing)
    let suite = "keeper.ping-quota." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.register(defaults: ["enabled": true])
    defer { defaults.removePersistentDomain(forName: suite) }
    let schedule = ScheduleEngine(anchorMinutes: 480)
    let node = schedule.nodes()[1]
    var clock = node.addingTimeInterval(5)
    let coordinator = ExecutionCoordinator(provider: provider, defaults: defaults, ledgerURL: quotaRoot.appendingPathComponent("resume-attempts.json"),
        pingTransport: quotaTransport, codexHome: auth, now: { clock })
    coordinator.observeKeepAlive(schedule: schedule, accountID: "pty-account", usage: nil, reason: nil)
    coordinator.ping(schedule: schedule, blockers: { [] })
    for _ in 0..<350 where coordinator.running { try await Task.sleep(nanoseconds: 10_000_000) }
    check(coordinator.lastPingResult?.outcome == .failed && coordinator.lastPingResult?.diagnostic?.reason.rawValue == "quota_exhausted" && reads == 2,
        "a real isolated quota refusal ends as a known failure without quota confirmation reads")
    coordinator.acknowledgePingResult()
    let readAt = coordinator.lastPingResult?.acknowledgedAt
    clock = node.addingTimeInterval(601)
    coordinator.observeKeepAlive(schedule: schedule, accountID: "pty-account", usage: nil, reason: nil)
    check(coordinator.lastPingResult?.outcome == .failed && coordinator.lastPingResult?.message.contains("额度不足") == true &&
        readAt != nil && coordinator.lastPingResult?.acknowledgedAt == readAt && !coordinator.lastPingResult!.needsAttention &&
        coordinator.hasAttemptedKeepAlive(node: node, accountID: "pty-account"),
        "the missed fixed opportunity retains its quota cause and original-node duplicate protection")
}

private struct IsolatedConfirmationUsage: UsageProvider {
    let readValue: () throws -> UsageSnapshot
    init(_ read: @escaping () throws -> UsageSnapshot) { readValue = read }
    func read() throws -> UsageSnapshot { try readValue() }
}

private final class RetryFixturePing: PingTransport {
    var count = 0
    var unsent = false
    var terminal: Date
    let ledger: URL
    var durable = false
    init(terminal: Date, ledger: URL) { self.terminal = terminal; self.ledger = ledger }
    func ping(before: UsageSnapshot, model: PingModel, provider: UsageProvider) throws -> UsageSnapshot { throw CodexConnectionError.invalidResponse }
    func perform(before: UsageSnapshot, model: PingModel, provider: UsageProvider, progress: @escaping (PingDiagnostic) -> Void) throws -> PingResult {
        if unsent { throw PingSubmissionError(underlying: CodexConnectionError.unavailable) }
        count += 1
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: ledger)) as? [String: Any]
        durable = (saved?["keys"] as? [String])?.count == count
        let diagnostic = PingDiagnostic(elapsedSeconds: 1, warningSeconds: 90, timeoutSeconds: 180,
            threadID: UUID().uuidString, turnID: UUID().uuidString, okReceived: true, taskCompleted: true, terminalAt: terminal)
        return PingResult(after: nil, diagnostic: diagnostic)
    }
    func cancel() {}
}

@MainActor private func checkKeepAliveRetry(_ root: URL, _ check: (Bool, String) -> Void) async throws {
    let suite = "keeper.retry." + UUID().uuidString, account = "retry-account"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.register(defaults: ["enabled": true])
    try writeKeepAliveAuthentication(home: root, account: account)
    var schedule = ScheduleEngine(anchorMinutes: 480)
    let node = schedule.nodes()[1]
    schedule.keepAliveResetAt = node.addingTimeInterval(5)
    var clock = node.addingTimeInterval(7)
    let ledger = root.appendingPathComponent("attempts.json")
    let ping = RetryFixturePing(terminal: clock, ledger: ledger)
    func start() -> ExecutionCoordinator {
        ExecutionCoordinator(defaults: defaults, ledgerURL: ledger, pingTransport: ping, codexHome: root, now: { clock })
    }
    var keeper: ExecutionCoordinator? = start()
    func send(_ usage: UsageSnapshot?, latest: UsageSnapshot? = nil) async throws {
        keeper!.ping(schedule: schedule, usage: usage, plannedAccountID: account,
            recheck: { (schedule, latest ?? usage) }, blockers: { [] })
        for _ in 0..<300 where keeper!.running { try await Task.sleep(nanoseconds: 10_000_000) }
        guard !keeper!.running else { throw CodexConnectionError.timeout }
    }
    try await send(nil)
    check(ping.count == 1 && ping.durable, "unknown quota permits one durable first attempt")
    keeper = nil
    keeper = start()
    schedule.keepAliveResetAt = node.addingTimeInterval(9)
    clock = node.addingTimeInterval(75)
    let reading = UsageSnapshot(fiveHour: QuotaWindow(usedPercent: 0, windowMinutes: 300, resetsAt: clock.addingTimeInterval(18000)),
        weekly: nil, capturedAt: clock, accountID: account, sourceFile: "app-server", zeroUseWindowActive: false)
    var exhausted = reading; exhausted.weekly = QuotaWindow(usedPercent: 100, windowMinutes: 10080, resetsAt: clock.addingTimeInterval(30000))
    var active = reading; active.zeroUseWindowActive = true
    var ambiguous = reading; ambiguous.zeroUseWindowActive = nil
    var old = reading; old.capturedAt = ping.terminal
    var stale = reading; stale.capturedAt = clock.addingTimeInterval(-61)
    var passive = reading; passive.sourceFile = "rollout"
    var foreign = reading; foreign.accountID = "other"
    for bad in [nil, active, ambiguous, old, stale, exhausted, passive, foreign] { try await send(bad) }
    try await send(reading, latest: active)
    try await send(reading, latest: exhausted)
    check(ping.count == 1, "a retry requires a new live same-account inactive sample and rechecks activity and exhaustion")
    keeper!.reconcileKeepAliveWindow(reading)
    keeper!.acknowledgePingResult()
    let acknowledged = keeper!.lastPingResult?.acknowledgedAt
    ping.unsent = true
    try await send(reading)
    check(ping.count == 1 && keeper!.lastPingResult?.attempt == 1, "a definitely unsent retry leaves the first terminal intact")
    ping.unsent = false; ping.terminal = clock
    try await send(reading)
    check(ping.count == 2 && ping.durable && keeper!.lastPingResult?.attempt == 2 && keeper!.lastPingResult?.node == node,
        "retry after restart and seconds of drift persists before submission under the original node")
    keeper = nil
    keeper = start()
    clock = clock.addingTimeInterval(2)
    var later = reading; later.capturedAt = clock
    try await send(later)
    check(ping.count == 2 && keeper!.lastPingResult?.attempt == 2, "restart cannot create a third submission")
    check(acknowledged != nil && keeper!.lastPingResult?.acknowledgedAt == acknowledged && !keeper!.lastPingResult!.needsAttention,
        "same-node retry and restart never restore an acknowledged result notification")
    let rows = try String(contentsOf: root.appendingPathComponent("execution-events.jsonl"), encoding: .utf8)
        .split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    check(rows.filter { $0["event"] as? String == "completed_pending" }.compactMap { ($0["ping_result"] as? [String: Any])?["attempt"] as? Int } == [1, 2],
        "both submitted attempts are independently traceable")
}

private struct PendingResultPing: PingTransport {
    func ping(before: UsageSnapshot, model: PingModel, provider: UsageProvider) throws -> UsageSnapshot { throw CodexConnectionError.invalidResponse }
    func perform(before: UsageSnapshot, model: PingModel, provider: UsageProvider, progress: @escaping (PingDiagnostic) -> Void) throws -> PingResult {
        PingResult(after: nil, diagnostic: PingDiagnostic(elapsedSeconds: 180, warningSeconds: 90, timeoutSeconds: 180,
            reason: .quotaRead, taskCompleted: true, outcome: "completed_pending"))
    }
    func cancel() {}
}

private final class CapabilityCacheTransport: CodexTransport {
    var account = "account-a"
    var effort = "low"
    var models = 0
    var readFailure: CodexConnectionError?
    func request(_ method: String, params: [String: Any]) throws -> [String: Any] {
        if method == "account/read" { return ["account": ["type": "chatgpt"]] }
        if method == "model/list" {
            models += 1
            return ["data": [["model": "gpt-6-luna", "supportedReasoningEfforts": [["reasoningEffort": effort]], "defaultReasoningEffort": effort]]]
        }
        if let readFailure { throw readFailure }
        return ["accountId": account, "rateLimits": ["primary": ["usedPercent": 1, "windowDurationMins": 300,
            "resetsAt": Date().addingTimeInterval(18000).timeIntervalSince1970]]]
    }
    func nextMessage(timeout: TimeInterval) throws -> [String: Any] { throw CodexConnectionError.timeout }
    func close() {}
}
