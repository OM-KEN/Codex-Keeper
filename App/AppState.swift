import Foundation
import Combine
import AppKit
import Network

@MainActor final class AppState: ObservableObject {
    private struct KeepAliveWindowReading: Codable {
        let accountID: String
        var reset: Date?
        var at: Date
        var lastReadAt: Date? = nil

        var latestEvidenceAt: Date { max(at, lastReadAt ?? .distantPast) }
    }

    let usage: UsageObserver
    let tokenHistory: TokenUsageHistoryObserver
    let sessions: SessionWatcher
    let execution: ExecutionCoordinator
    @Published private(set) var schedule: ScheduleEngine
    @Published private(set) var nextNodeText = "–"
    @Published private(set) var blockedSessions: [BlockedSession] = []
    @Published private(set) var decision: KeeperDecision?
    @Published private(set) var choices = ResumeChoices()
    @Published private(set) var nextAction: NextAction?
    @Published private(set) var displayAccountID: String?
    private var accountStates: [String: AccountResumeRuntime] = [:]
    private var pauseRegistry: [String: BlockedSession] = [:]
    private var observedStartups = Set<String>()
    @Published private(set) var recoveryReminderTasks: [BlockedSession] = []
    private let defaults: UserDefaults
    private let runtimeURL: URL
    private let codexHome: URL
    private let monitoring: Bool
    private var authenticationAccountID: String?
    private let now: () -> Date
    private let diagnoseScheduling: Bool
    private var savedRuntime: Data?
    private var runtimeHealthy = true
    private var runtimeReadFailed = false
    private var previousUsage: UsageSnapshot?
    private var keepAliveWindowReading: KeepAliveWindowReading?
    private var observedSessions: [SessionActivity] = []
    private var observedAuthentication: AuthenticationObservation?
    private var monitoringSettings: [String] = []
    private var environmentDay: Date?
    private var environmentTimeZone = Calendar.current.timeZone.identifier
    private var naturalRecoveries = Set<String>()
    private var heldForPlan = Set<String>()
    private var network: NWPathMonitor?
    private let monitorsAutomatically: Bool
    private var monitoringEnabled: Bool?
    private var networkAvailable: Bool?
    private var confirmed: [String: BlockedSession] = [:]
    private var workspaceAtBlock: [String: String] = [:]
    private var workspaceCapturing = Set<String>()
    private var accountBindings: [String: String] = [:]
    private var ticker: Timer?
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()

    init(provider: UsageProvider = AppServerUsageProvider(), defaults: UserDefaults = .standard,
         runtimeURL: URL? = nil, codexHome: URL = CodexEnvironment.home,
         execution: ExecutionCoordinator? = nil, startMonitoring: Bool = true, now: @escaping () -> Date = Date.init,
         diagnoseScheduling: Bool = ProcessInfo.processInfo.arguments.contains("--diagnose-scheduling")) {
        self.defaults = defaults
        self.codexHome = codexHome
        monitoring = startMonitoring
        self.now = now
        self.diagnoseScheduling = diagnoseScheduling
        self.monitorsAutomatically = startMonitoring
        self.runtimeURL = runtimeURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CodexKeeper/pending-runtime.json")
        usage = UsageObserver(codexHome: codexHome, provider: provider, logURL: self.runtimeURL.deletingLastPathComponent().appendingPathComponent("usage-transitions.jsonl"), now: now)
        tokenHistory = TokenUsageHistoryObserver(home: codexHome, support: self.runtimeURL.deletingLastPathComponent())
        let scanWorker = SessionScanWorker(codexHome: codexHome)
        sessions = SessionWatcher(codexHome: codexHome, worker: scanWorker)
        self.execution = execution ?? ExecutionCoordinator(provider: provider, defaults: defaults,
            ledgerURL: self.runtimeURL.deletingLastPathComponent().appendingPathComponent("resume-attempts.json"), codexHome: codexHome, scanWorker: scanWorker, now: now)
        schedule = ScheduleEngine(anchorMinutes: defaults.object(forKey: "dailyAnchorMinutes") as? Int ?? 480)
        do { try restoreRuntime() }
        catch {
            if (error as? CocoaError)?.code != .fileReadNoSuchFile {
                runtimeReadFailed = true; runtimeHealthy = false
            }
        }
        observedStartups = Set(self.execution.operations.values.filter { $0.respondedAt != nil }.map(\.id))
        self.execution.$operations.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] operations in
            guard let self else { return }
            let responded = Set(operations.values.filter { $0.respondedAt != nil }.map(\.id))
            if !responded.subtracting(self.observedStartups).isEmpty {
                self.observedStartups.formUnion(responded)
                self.requestAutomaticRefresh(source: "resume_started")
                self.sessions.refresh()
            }
            self.recompute(allowExecution: false)
        }.store(in: &cancellables)
        // Advance scheduling from a fully committed read, without waiting for UI notification delivery.
        usage.onRefreshCompleted = { [weak self] in
            guard let self else { return }
            self.recompute(source: "usage")
        }
        usage.onPassiveChange = { [weak self] in self?.recompute(allowExecution: false, source: "passive_usage") }
        usage.onRolloutPathsChanged = { [weak self] paths, fullRescan in self?.sessions.filesChanged(paths: paths, fullRescan: fullRescan) }
        sessions.onRefreshCompleted = { [weak self] in
            self?.usage.rescanPassive()
            self?.recompute(source: "sessions")
        }
        self.execution.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        usage.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        tokenHistory.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        self.execution.$running.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] running in
            if !running, self?.execution.lastFailure == nil { self?.requestAutomaticRefresh(source: "execution_finished") }
            self?.recompute(allowExecution: false)
        }.store(in: &cancellables)
        monitoringSettings = settingsFingerprint()
        environmentDay = Calendar.current.startOfDay(for: now())
        sessions.ignoredPauses = pauseRegistry.filter { choices.ignoredEpisodes?.contains($0.value.episodeKey) == true }
        sessions.watchedIDs = Set(confirmed.values.filter { choices.ignoredEpisodes?.contains($0.episodeKey) != true }.map(\.id)).union(self.execution.busyThreadIDs)
        sessions.watchedPaths = self.execution.protectedPaths
        observers.append(NotificationCenter.default.addObserver(forName: CodexLocator.fallbackPathChanged, object: defaults, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.execution.relocateKeepAlive()
                self?.refresh(manual: true, source: "cli_path")
            }
        })
        guard startMonitoring else { recompute(allowExecution: false); return }
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.preferencesChanged() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.environmentChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.environmentChanged() }
        })
        for name in [Notification.Name.NSSystemTimeZoneDidChange, Notification.Name.NSCalendarDayChanged] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.environmentChanged() }
            })
        }
        synchronizeMonitoring()
        recompute()
    }

    private func synchronizeMonitoring() {
        guard monitorsAutomatically, monitoringEnabled != enabled else { return }
        monitoringEnabled = enabled
        if enabled {
            sessions.start()
            tokenHistory.start()
            usage.start()
            execution.maintainKeepAlive(forceCheck: true)
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let available = path.status == .satisfied
                Task { @MainActor in self?.networkChanged(available: available) }
            }
            network = monitor
            monitor.start(queue: DispatchQueue(label: "keeper.network"))
            ticker = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.recompute(source: "timer") }
            }
            if let ticker { RunLoop.main.add(ticker, forMode: .common) }
        } else {
            ticker?.invalidate(); ticker = nil
            network?.cancel(); network = nil; networkAvailable = nil
            usage.stop()
            sessions.stop()
            tokenHistory.stop()
            execution.cancelCurrent()
        }
    }

    var availableTasks: [BlockedSession] { choices.available(blockedSessions).filter { !execution.hasAttempted($0, accountID: displayAccountID) } }
    var selectedTasks: [BlockedSession] { choices.selected(availableTasks) }

    func setSelected(_ task: BlockedSession, _ selected: Bool) {
        guard !runtimeReadFailed, !execution.isContentLocked(task, accountID: displayAccountID) else { return }
        if selected { choices.deselectedEpisodes.remove(task.episodeKey) }
        else { choices.deselectedEpisodes.insert(task.episodeKey) }
        recompute()
    }
    func setMessageMode(_ task: BlockedSession, _ mode: ResumeMessageMode) {
        guard !runtimeReadFailed, !execution.isContentLocked(task, accountID: displayAccountID) else { return }
        if choices.messageModes == nil { choices.messageModes = [:] }
        choices.messageModes?[task.episodeKey] = mode
        recompute()
    }
    func setMessage(_ task: BlockedSession, _ message: String) {
        guard !runtimeReadFailed, !execution.isContentLocked(task, accountID: displayAccountID) else { return }
        choices.messages[task.episodeKey] = message
        recompute()
    }
    var cancellationPlan: (resume: Date, keepAlive: Date?)? {
        let now = now()
        guard !execution.running, defaults.bool(forKey: "enabled"),
              let plan = nextAction, plan.mode == .resume, let resume = plan.date,
              usage.snapshot?.isFresh(at: now) == true else { return nil }
        let alternative = DecisionEngine(schedule: schedule).plan(now: now, enabled: true, keepAliveEnabled: keepAliveEnabled,
            autoResume: false, earlyRecoveryPolicy: "keepPlan", usage: usage.snapshot, blocked: [])
        return (resume, alternative.date)
    }

    func useKeepAlive(for tasks: [BlockedSession]) {
        guard !runtimeReadFailed else { return }
        choices.useKeepAlive(for: tasks.filter { !execution.isContentLocked($0, accountID: displayAccountID) })
        recompute()
    }
    func refresh(manual: Bool = false, source: String = "manual") {
        guard enabled else { return }
        if manual, runtimeReadFailed { try? restoreRuntime() }
        if manual && (source == "button" || source == "manual") { tokenHistory.refreshNow() }
        else { tokenHistory.refreshIfDue() }
        usage.refresh(manual: manual, source: source); sessions.refresh(); recompute(source: source)
    }

    func environmentChanged(source: String = "environment", invalidateKeepAlive: Bool = true) {
        synchronizeMonitoring()
        guard enabled else { recompute(allowExecution: false, source: source); return }
        if monitoring { execution.maintainKeepAlive(forceCheck: true) }
        environmentDay = Calendar.current.startOfDay(for: now())
        environmentTimeZone = Calendar.current.timeZone.identifier
        tokenHistory.refreshIfDue()
        previousUsage = nil
        naturalRecoveries.removeAll()
        execution.invalidatePreparations(keepAlive: invalidateKeepAlive)
        usage.invalidate()
        requestAutomaticRefresh(source: source)
        sessions.refresh()
        recompute()
    }

    func networkChanged(available: Bool) {
        guard enabled else { return }
        guard networkAvailable == available else {
            networkAvailable = available
            environmentChanged(source: "network")
            return
        }
        // A repeated path signal still checks local identity/activity. Quota reads keep their
        // cadence; every actual submission has its own fresh account/quota preflight.
        sessions.refresh()
        if !usage.refreshing, !usage.hasReliableReading || usage.lastError != nil ||
            usage.nextAutomaticRefreshAt.map({ $0 <= now() }) == true {
            usage.refresh(source: "network")
        }
        recompute()
    }

    private func settingsFingerprint() -> [String] {
        ["enabled", "autoResume", "dailyAnchorMinutes", "earlyRecoveryPolicy", "resumeWorkspaceReminder",
         ResumeMessagePreferences.modeKey, "resumeMessage", "keepAliveEnabled"].map { defaults.object(forKey: $0).map { String(describing: $0) } ?? "" }
    }

    private func preferencesChanged() {
        let settings = settingsFingerprint()
        guard monitoringSettings != settings else { return }
        if monitoringSettings.dropLast() == settings.dropLast() { recompute(); return }
        let changesKeepAlive = monitoringSettings[0] != settings[0] || monitoringSettings[2] != settings[2] || monitoringSettings.last != settings.last
        monitoringSettings = settings
        environmentChanged(invalidateKeepAlive: changesKeepAlive)
    }

    private func requestAutomaticRefresh(source: String, occurredAt: Date? = nil) {
        guard enabled else { return }
        if let occurredAt, let started = usage.lastRefreshStartedAt, occurredAt <= started { return }
        usage.setPolling(UsagePollingPolicy(interval: UsagePollingPolicy.activeInterval, wakeAt: nil),
            retryOpportunity: usageRetryOpportunity(at: now()))
        usage.refresh(source: source, critical: true)
    }

    private var automaticResumeCandidates: [BlockedSession] {
        selectedTasks.filter {
            execution.latestOperation(for: $0, accountID: accountBindings[$0.id])?.blocksAutomaticRetry != true
        }
    }

    private var hasAutomaticResumeDemand: Bool {
        automaticResumeEnabled && runtimeHealthy && sessions.detectionError == nil && automaticResumeCandidates.contains {
            choices.recoveryDecisions?[$0.episodeKey] == nil && $0.identityUncertain != true
        }
    }

    private func usageRetryOpportunity(at now: Date) -> UsageRetryOpportunity? {
        guard enabled else { return nil }
        if keepAliveEnabled, let opportunity = schedule.retryOpportunity(at: now) { return opportunity }
        guard hasAutomaticResumeDemand, let node = schedule.currentNode(at: now) else { return nil }
        return UsageRetryOpportunity(node: node, end: node.addingTimeInterval(ScheduleEngine.alignmentTolerance))
    }

    private func currentKeepAliveUsage(accountID: String?, at now: Date) -> UsageSnapshot? {
        guard let accountID, usage.hasReliableReading, usage.lastError == nil,
              let reading = usage.snapshot, reading.accountID == accountID, reading.isFresh(at: now) else { return nil }
        return reading
    }

    private func unconfirmedKeepAliveAt(for accountID: String?) -> Date? {
        guard let accountID, let result = execution.pingResults.last(where: { $0.accountID == accountID }),
              [.windowPending, .unknown].contains(result.outcome) else { return nil }
        return result.at
    }

    private func observeKeepAliveWindow(accountID: String?, usage: UsageSnapshot?, at now: Date) {
        guard let accountID else { keepAliveWindowReading = nil; return }
        let key = "keepAliveWindowReading"
        if keepAliveWindowReading?.accountID != accountID {
            keepAliveWindowReading = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(KeepAliveWindowReading.self, from: $0) }
                .flatMap { $0.accountID == accountID ? $0 : nil }
        }
        if (keepAliveWindowReading?.latestEvidenceAt ?? .distantPast) > now.addingTimeInterval(5) {
            keepAliveWindowReading = nil
        }
        let previous = keepAliveWindowReading
        var reading = previous ?? KeepAliveWindowReading(accountID: accountID, reset: nil, at: .distantPast)
        let confirmed = execution.confirmations.lazy.filter {
            $0.accountID == accountID && $0.confirmedAt <= now && $0.keepAliveReadingAt != nil
        }.max { ($0.keepAliveReadingAt ?? .distantPast) < ($1.keepAliveReadingAt ?? .distantPast) }
        let confirmationSample = confirmed?.keepAliveReadingAt
        // On a timestamp tie, retain the read collected after the completed request.
        if let sampledAt = confirmationSample, sampledAt >= reading.at {
            reading.reset = confirmed?.keepAliveResetAt
            reading.at = sampledAt
        }
        if let usage {
            let inactive = PingConfirmation.noWindow(usage, now: now)
            if let five = usage.fiveHour, five.windowMinutes == 300,
               usage.capturedAt >= reading.at, usage.capturedAt != confirmationSample {
                if usage.activeFiveHourWindow == true {
                    reading.reset = five.resetsAt
                    reading.at = usage.capturedAt
                } else if inactive {
                    // The inactive sample has a synthetic deadline. Keep an expired real opportunity.
                    reading.reset = reading.reset.flatMap { $0 <= usage.capturedAt ? $0 : nil }
                    reading.at = usage.capturedAt
                }
            }
            if usage.weekly != nil || usage.activeFiveHourWindow == true || inactive {
                reading.lastReadAt = max(reading.lastReadAt ?? .distantPast, usage.capturedAt)
            }
            execution.reconcileKeepAliveWindow(usage)
        }
        guard reading.latestEvidenceAt != .distantPast else { return }
        keepAliveWindowReading = reading
        let resolvesWait = unconfirmedKeepAliveAt(for: accountID).map {
            (previous?.latestEvidenceAt ?? .distantPast) <= $0 && $0 < reading.latestEvidenceAt
        } ?? false
        if previous == nil || previous?.reset != reading.reset || resolvesWait, let data = try? JSONEncoder().encode(reading) {
            defaults.set(data, forKey: key)
        }
    }

    private func observeSessions() {
        let authentication = sessions.authentication
        if observedAuthentication != authentication {
            let currentAccount = (try? PingAuthentication.read(home: codexHome))?.accountID
            let changedAccount = currentAccount != nil && authenticationAccountID != nil && currentAccount != authenticationAccountID
            if observedAuthentication != nil {
                previousUsage = nil; naturalRecoveries.removeAll()
                execution.invalidatePreparations(keepAlive: changedAccount)
                usage.authenticationDidChange()
                if monitoring && enabled {
                    if changedAccount { execution.relocateKeepAlive() }
                    else { execution.maintainKeepAlive() }
                }
            }
            authenticationAccountID = currentAccount
            tokenHistory.authenticationDidChange(to: currentAccount)
        }
        observedAuthentication = authentication
        let previous = Dictionary(observedSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let event = sessions.sessions.compactMap({ session -> Date? in
            guard let stopped = session.quotaBlockedAt, stopped > (previous[session.id]?.quotaBlockedAt ?? .distantPast) else { return nil }
            return stopped
        }).max() {
            requestAutomaticRefresh(source: "quota_stop", occurredAt: event)
        }
        observedSessions = sessions.sessions
    }

    private func updateUsagePolling(at now: Date) {
        let reliable = usage.hasReliableReading && usage.lastError == nil && sessions.authentication != .unreadable
        let policy = UsagePollingPolicy.evaluate(now: now, schedule: schedule, enabled: enabled, keepAliveEnabled: keepAliveEnabled,
            scanned: sessions.hasScanned, scanError: sessions.detectionError, reliableUsage: reliable,
            usage: usage.snapshot, runningTask: execution.hasBusyTasks || sessions.sessions.contains { $0.taskRunning },
            resumeDemand: hasAutomaticResumeDemand,
            executing: execution.running, criticalRefresh: usage.criticalRefreshPending,
            recoveryDates: availableTasks.flatMap { [$0.fiveHourResetAt, $0.weeklyResetAt].compactMap { $0 } })
        usage.setPolling(policy, retryOpportunity: usageRetryOpportunity(at: now))
    }

    private func observeRecovery(_ snapshot: UsageSnapshot?) -> Date? {
        defer { previousUsage = snapshot }
        guard let new = snapshot else { return nil }
        var passiveEarly: Date?
        if let evidence = usage.verifiedPassiveRecovery(at: now()) {
            let exhausted = [evidence.before.fiveHour, evidence.before.weekly].compactMap { $0 }.filter { $0.usedPercent >= 100 }
            if let reset = exhausted.map(\.resetsAt).max() {
                let matching = blockedSessions.filter {
                    accountBindings[$0.id] == new.accountID && evidence.before.capturedAt > $0.blockedAt &&
                    evidence.after.capturedAt > evidence.before.capturedAt &&
                    UsageRecovery.hasAvailableQuota(for: $0, usage: new, boundAccount: accountBindings[$0.id], now: now())
                }
                if evidence.before.capturedAt < reset, reset.timeIntervalSince(evidence.before.capturedAt) <= 90,
                   evidence.after.capturedAt >= reset, evidence.after.capturedAt.timeIntervalSince(reset) <= 90 {
                    naturalRecoveries.formUnion(matching.map(\.episodeKey))
                } else if reset.timeIntervalSince(evidence.after.capturedAt) > 90, !matching.isEmpty {
                    // Explicit local transition plus a subsequent live read; neither sample is re-labelled app-server.
                    passiveEarly = evidence.before.capturedAt
                }
            }
        }
        guard let old = previousUsage else { return passiveEarly }
        if UsageRecovery.isNatural(from: old, to: new, now: now()) {
            naturalRecoveries.formUnion(blockedSessions.filter {
                accountBindings[$0.id] == new.accountID && new.capturedAt > $0.blockedAt
            }.map(\.episodeKey))
        }
        let recoveredStop = blockedSessions.contains {
            UsageRecovery.isEarlyAfterQuotaStop($0, from: old, usage: new, boundAccount: accountBindings[$0.id], now: now())
        }
        return UsageRecovery.isEarly(from: old, to: new, now: now()) || recoveredStop ? old.capturedAt : passiveEarly
    }

    private func hasConfirmedRecovery(for target: BlockedSession) -> Bool {
        let now = now()
        let keepPlan = defaults.string(forKey: "earlyRecoveryPolicy") == "keepPlan"
        return naturalRecoveries.contains(target.episodeKey) || (!keepPlan &&
            UsageRecovery.canResumeAfterScheduledReset(target, usage: usage.snapshot,
                boundAccount: accountBindings[target.id], now: now))
    }

    @discardableResult private func startResume(manual: Bool = false, tasks: [BlockedSession]? = nil,
                                               commit: (Set<String>) -> Bool = { _ in true }) -> Set<String> {
        let chosen = tasks ?? selectedTasks
        let keys = Set(chosen.map(\.episodeKey))
        let requests = chosen.map { target in
            ResumeRequest(target: target,
                prompt: choices.message(for: target, default: ResumeMessagePreferences.current(defaults: defaults)),
                accountID: accountBindings[target.id], workspace: workspaceAtBlock[target.episodeKey], messageMode: choices.mode(for: target),
                observedRecovery: hasConfirmedRecovery(for: target), heldForPlan: heldForPlan.contains(target.episodeKey))
        }
        let intended = Dictionary(uniqueKeysWithValues: requests.map { ($0.target.episodeKey, $0) })
        return execution.resume(requests, schedule: schedule, manual: manual, commit: commit,
            blockers: { [weak self] key in
                guard let self else { return [.appStateUnavailable] }
                return self.resumeBlockers(key: key, intended: intended[key], admitted: keys.contains(key), manual: manual)
            })
    }

    func resumeBlockers(key: String, intended: ResumeRequest?, admitted: Bool, manual: Bool) -> [ResumePreflightReason] {
        var reasons: [ResumePreflightReason] = []
        if !admitted || !selectedTasks.contains(where: { $0.episodeKey == key }) { reasons.append(.selectionChanged) }
        if !runtimeHealthy { reasons.append(.runtimeUnhealthy) }
        if sessions.detectionError != nil { reasons.append(.sessionScanFailed) }
        if !defaults.bool(forKey: "autoResume") { reasons.append(.autoResumeDisabled) }
        if let expected = intended {
            if choices.mode(for: expected.target) != expected.messageMode { reasons.append(.messageModeChanged) }
            if choices.message(for: expected.target, default: ResumeMessagePreferences.current(defaults: defaults)) != expected.prompt { reasons.append(.promptChanged) }
        } else if !reasons.contains(.selectionChanged) { reasons.append(.selectionChanged) }
        let recovery = choices.recoveryDecisions?[key]
        if manual ? (recovery != nil && recovery?.phase != .responded) : recovery != nil { reasons.append(.recoveryChoiceChanged) }
        return reasons
    }

    func recompute(allowExecution: Bool = true, source: String = "state") {
        synchronizeMonitoring()
        tokenHistory.refreshIfDue()
        let now = now()
        if monitoring && enabled { execution.maintainKeepAlive() }
        defer {
            if diagnoseScheduling {
                let kind: String
                switch decision { case .ping: kind = "ping"; case .resume: kind = "resume"; case .wait: kind = "wait"; case .skip: kind = "skip"; case nil: kind = "none" }
                usage.recordSchedulingState([
                    "decision": kind, "allow_execution": allowExecution,
                    "enabled": enabled, "auto_resume": automaticResumeEnabled, "runtime_healthy": runtimeHealthy,
                    "usage_reliable": usage.hasReliableReading, "usage_fresh": usage.snapshot?.isFresh(at: now) == true,
                    "usage_failed": usage.lastError != nil, "usage_refreshing": usage.refreshing,
                    "critical_refresh": usage.criticalRefreshPending,
                    "scanned": sessions.hasScanned, "scan_failed": sessions.detectionError != nil,
                    "scan_failures": sessions.scanFailures.map(\.logValue),
                    "scan_recent": sessions.scannedAt.map { (-5...60).contains(now.timeIntervalSince($0)) } ?? false,
                    "blocked": blockedSessions.count, "selected": selectedTasks.count,
                    "executing": execution.running, "protected": execution.busyThreadIDs.count,
                    "preparing": execution.operations.values.filter { $0.phase == .preparing }.count
                ], source: source)
            }
        }
        if sessions.hasScanned { observeSessions() }
        let settings = settingsFingerprint()
        let day = Calendar.current.startOfDay(for: now)
        if monitoringSettings != settings, monitoringSettings.dropLast() == settings.dropLast(),
           environmentDay == day, environmentTimeZone == Calendar.current.timeZone.identifier {
            monitoringSettings = settings
            execution.revokeKeepAlivePreparation()
            if monitoring { execution.maintainKeepAlive(forceCheck: true) }
        } else if monitoringSettings != settings || environmentDay != day || environmentTimeZone != Calendar.current.timeZone.identifier {
            let changesKeepAlive = monitoringSettings[0] != settings[0] || monitoringSettings[2] != settings[2] ||
                monitoringSettings.last != settings.last ||
                environmentDay != day || environmentTimeZone != Calendar.current.timeZone.identifier
            monitoringSettings = settings
            environmentDay = day
            environmentTimeZone = Calendar.current.timeZone.identifier
            previousUsage = nil
            naturalRecoveries.removeAll()
            execution.invalidatePreparations(keepAlive: changesKeepAlive)
            usage.invalidate()
            requestAutomaticRefresh(source: "plan_environment")
        }
        if !defaults.bool(forKey: "enabled"), execution.running { execution.cancelCurrent() }
        execution.reconcile(sessions: sessions.sessions, scannedAt: sessions.scannedAt, healthy: sessions.hasScanned && sessions.detectionError == nil)
        if !usage.criticalRefreshPending, usage.hasReliableReading, usage.lastError == nil,
           let snapshot = usage.snapshot, snapshot.isFresh(at: now), let account = snapshot.accountID, !account.isEmpty {
            switchAccount(to: account)
        }
        let pingAccount = (try? PingAuthentication.read(home: codexHome))?.accountID
        let keepAliveUsage = currentKeepAliveUsage(accountID: pingAccount, at: now)
        observeKeepAliveWindow(accountID: pingAccount, usage: keepAliveUsage, at: now)
        var updatedSchedule = ScheduleEngine(anchorMinutes: defaults.object(forKey: "dailyAnchorMinutes") as? Int ?? 480,
            keepAliveResetAt: keepAliveWindowReading?.reset)
        if let reset = updatedSchedule.keepAliveResetAt {
            let start = reset.addingTimeInterval(-ScheduleEngine.windowDuration)
            let confirmation = execution.confirmations.last {
                $0.accountID == pingAccount && $0.confirmedAt <= now && (!$0.existingWindow || $0.keepAliveAnchor != nil) &&
                    $0.matchesKeepAliveWindow(reset: reset)
            }
            updatedSchedule.keepAliveWindowOnPlan = updatedSchedule.isWindowOnPlan(startingAt: start, confirmation: confirmation,
                history: execution.confirmations)
        }
        schedule = updatedSchedule
        if sessions.hasScanned && sessions.detectionError == nil { confirmed = confirmed.filter { id, target in
            sessions.sessions.contains { $0.id == id && !$0.taskRunning && ($0.lastUserMessageAt ?? .distantPast) <= target.blockedAt && ($0.lastTaskStartedAt ?? .distantPast) <= target.blockedAt && ($0.lastAbortedAt ?? .distantPast) <= target.blockedAt && ($0.lastAssistantMessageAt ?? .distantPast) <= target.blockedAt }
        }
        }
        let detected = BlockedSessionDetector.detect(in: sessions.sessions).filter { raw in
            !accountStates.contains { account, state in
                guard account != displayAccountID, state.accounts[raw.id] == account,
                      let previous = state.pauses[raw.id] else { return false }
                return raw.stabilized(from: previous).episodeKey == previous.episodeKey
            }
        }.map { raw -> BlockedSession in
            let previous = pauseRegistry[raw.id] ?? confirmed[raw.id]
            var target = raw.stabilized(from: previous)
            if let previous, previous.episodeKey == target.episodeKey, previous.cwd != target.cwd {
                workspaceAtBlock.removeValue(forKey: target.episodeKey)
                workspaceCapturing.remove(target.episodeKey)
            }
            if target.retryQuota == nil,
               let attempt = execution.operations.values.filter({ $0.target.id == raw.id && $0.accountID == displayAccountID &&
                   $0.terminal == .quotaStopped && $0.turnID == raw.stoppedTurnID }).max(by: { $0.actionAt < $1.actionAt }),
               target.episodeKey != attempt.target.episodeKey { target.retryQuota = attempt.quotaBefore }
            pauseRegistry[raw.id] = target
            return target
        }
        blockedSessions = (detected + confirmed.values.filter { c in !detected.contains { $0.id == c.id } }).sorted { $0.blockedAt > $1.blockedAt }
        for target in blockedSessions where capturesWorkspaceChanges && now.timeIntervalSince(target.blockedAt) < 30 {
            let key = target.episodeKey
            if workspaceAtBlock[key] == nil, workspaceCapturing.insert(key).inserted {
                Task {
                    guard capturesWorkspaceChanges else { workspaceCapturing.remove(key); return }
                    let fingerprint = await Task.detached { WorkspaceGuard.fingerprint(cwd: target.cwd) }.value
                    guard blockedSessions.contains(where: { $0.episodeKey == key && $0.cwd == target.cwd }) else { return }
                    workspaceAtBlock[key] = fingerprint
                }
            }
        }
        let trustedBindings = accountBindings
        if !usage.criticalRefreshPending, usage.hasReliableReading, usage.lastError == nil,
           let snapshot = usage.snapshot, snapshot.isFresh(at: now), let account = snapshot.accountID {
            for session in blockedSessions where accountBindings[session.id] == nil { accountBindings[session.id] = account }
        }
        execution.restoreLegacyEvidence(for: blockedSessions, boundAccounts: trustedBindings)
        if runtimeHealthy, sessions.hasScanned, sessions.detectionError == nil,
           !usage.criticalRefreshPending, usage.hasReliableReading, usage.lastError == nil,
           let snapshot = usage.snapshot, snapshot.isFresh(at: now) {
            for target in selectedTasks where choices.recoveryDecisions?[target.episodeKey]?.phase == .responded &&
                accountBindings[target.id] == snapshot.accountID && target.identityUncertain != true {
                execution.restoreUnsubmittedChoice(for: target, accountID: accountBindings[target.id])
            }
        }
        blockedSessions = blockedSessions.map { target in
            let supported = target.withRecoveryEvidence(from: confirmed[target.id], usage: usage.snapshot,
                boundAccount: accountBindings[target.id], now: now)
            if supported.fiveHourResetAt != nil || supported.weeklyResetAt != nil {
                confirmed[target.id] = supported
            } else if confirmed[target.id]?.episodeKey != target.episodeKey {
                confirmed.removeValue(forKey: target.id)
            }
            return supported
        }
        // Recovery evidence and admission must use the same snapshot in this recomputation.
        let earlyRecoveryAt = observeRecovery(usage.snapshot)
        sessions.watchedPaths = execution.protectedPaths
        sessions.ignoredPauses = pauseRegistry.filter { choices.ignoredEpisodes?.contains($0.value.episodeKey) == true }
        sessions.watchedIDs = Set((blockedSessions + Array(confirmed.values)).filter { choices.ignoredEpisodes?.contains($0.episodeKey) != true }.map(\.id)).union(execution.busyThreadIDs)
            .union(sessions.sessions.filter { $0.taskRunning }.map(\.id))
        if sessions.hasScanned && sessions.detectionError == nil {
            let current = Set(blockedSessions.filter { !execution.hasAttempted($0, accountID: displayAccountID) }.map(\.episodeKey))
            choices.recoveryDecisions = choices.recoveryDecisions?.filter { current.contains($0.key) }
        }
        let earlyPolicy = defaults.string(forKey: "earlyRecoveryPolicy") ?? "ask"
        let candidates = automaticResumeCandidates
        if defaults.bool(forKey: "enabled"), defaults.bool(forKey: "autoResume"), earlyPolicy == "ask",
           sessions.hasScanned, sessions.detectionError == nil {
            for target in candidates where !heldForPlan.contains(target.episodeKey) {
                if UsageRecovery.hasAvailableQuota(for: target, usage: usage.snapshot,
                    boundAccount: accountBindings[target.id], now: now) {
                    if hasConfirmedRecovery(for: target) {
                        if choices.recoveryDecisions?[target.episodeKey]?.phase != .responded {
                            choices.recoveryDecisions?.removeValue(forKey: target.episodeKey)
                        }
                    } else if let earlyRecoveryAt, earlyRecoveryAt > target.blockedAt {
                        choices.requestRecoveryDecision(for: target, now: now)
                        confirmed[target.id] = target
                    }
                }
            }
        }
        let runtimeSaved = saveRuntime()
        let reminders = runtimeSaved && defaults.bool(forKey: "enabled") && defaults.bool(forKey: "autoResume") && sessions.detectionError == nil ? candidates.filter {
            !(choices.ignoredEpisodes?.contains($0.episodeKey) ?? false) && choices.recoveryDecisions?[$0.episodeKey]?.phase != .responded &&
            choices.recoveryDecisions?[$0.episodeKey]?.notification == .pending &&
            UsageRecovery.hasAvailableQuota(for: $0, usage: usage.snapshot, boundAccount: accountBindings[$0.id], now: now)
        } : []
        if recoveryReminderTasks != reminders { recoveryReminderTasks = reminders }
        let chosen = defaults.bool(forKey: "autoResume") && runtimeSaved && sessions.detectionError == nil ? candidates : []
        let automatic = chosen.filter { choices.recoveryDecisions?[$0.episodeKey] == nil }
        let engine = DecisionEngine(schedule: schedule)
        let awaitingWindow = unconfirmedKeepAliveAt(for: pingAccount).map { $0 >= (keepAliveWindowReading?.latestEvidenceAt ?? .distantPast) } ?? false
        var keepAlivePlan = engine.plan(now: now, enabled: enabled, keepAliveEnabled: keepAliveEnabled, autoResume: false,
            earlyRecoveryPolicy: earlyPolicy, usage: keepAliveUsage, blocked: [])
        if enabled && keepAliveEnabled {
            if awaitingWindow {
                keepAlivePlan = NextAction(mode: .keepAlive, date: nil, decision: .wait(reason: "等待额度同步"), note: "等待额度同步")
            } else if case .ping = keepAlivePlan.decision, let node = schedule.currentKeepAliveNode(at: now),
                      execution.hasAttemptedKeepAlive(node: node, accountID: pingAccount, schedule: schedule) {
                keepAlivePlan = NextAction(mode: .keepAlive, date: schedule.nextKeepAliveNode(after: now),
                    decision: .wait(reason: "等待下一可行计划节点"), note: "")
            }
        }
        func checkedPlan(for targets: [BlockedSession]) -> NextAction {
            guard !targets.isEmpty else { return keepAlivePlan }
            var plan = engine.plan(now: now, enabled: enabled, keepAliveEnabled: keepAliveEnabled, autoResume: defaults.bool(forKey: "autoResume"),
                earlyRecoveryPolicy: earlyPolicy, usage: usage.snapshot, blocked: targets,
                reservationUsage: usage.displaySnapshot,
                observedRecovery: !targets.isEmpty && targets.allSatisfy { hasConfirmedRecovery(for: $0) },
                heldForPlan: targets.contains { heldForPlan.contains($0.episodeKey) },
                needsRecoveryDecision: targets.contains { choices.recoveryDecisions?[$0.episodeKey]?.phase != .responded && choices.recoveryDecisions?[$0.episodeKey] != nil },
                reserveIdleDate: usage.hasReliableReading && usage.lastError == nil &&
                    sessions.hasScanned && sessions.detectionError == nil && sessions.authentication != .unreadable)
            if defaults.bool(forKey: "enabled"), !targets.isEmpty, targets.allSatisfy({ choices.recoveryDecisions?[$0.episodeKey]?.phase == .responded }) {
                plan = keepAlivePlan
            }
            if defaults.bool(forKey: "enabled"), targets.contains(where: { target in
                guard let snapshot = usage.snapshot, snapshot.isFresh(at: now) else { return false }
                return (target.fiveHourResetAt != nil && snapshot.fiveHour == nil) || (target.weeklyResetAt != nil && snapshot.weekly == nil)
            }) {
                plan = NextAction(mode: .resume, date: nil, decision: .wait(reason: "等待额度恢复确认"), note: "等待额度恢复确认")
            }
            if defaults.bool(forKey: "enabled"), !usage.criticalRefreshPending, usage.hasReliableReading, usage.lastError == nil,
               usage.snapshot?.isFresh(at: now) == true, let account = usage.snapshot?.accountID, !account.isEmpty,
               targets.contains(where: { accountBindings[$0.id].map { $0 != account } == true }) {
                plan = NextAction(mode: .resume, date: nil, decision: .wait(reason: "账户已改变"), note: "账户已改变")
            }
            if defaults.bool(forKey: "enabled"), !targets.isEmpty, let error = sessions.detectionError {
                plan = NextAction(mode: plan.mode, date: nil, decision: .wait(reason: error), note: error)
            }
            if targets.contains(where: { $0.identityUncertain == true }) {
                plan = keepAlivePlan
                if case .ping = plan.decision { plan.date = schedule.nextKeepAliveNode(after: now) }
                plan.decision = .wait(reason: "正在确认中")
            }
            if targets.contains(where: { execution.busyThreadIDs.contains($0.id) }), case .resume = plan.decision {
                plan = keepAlivePlan
                if case .ping = plan.decision {
                    plan.date = schedule.nextKeepAliveNode(after: now)
                    plan.decision = .wait(reason: "等待下一可行计划节点")
                }
            }
            if !targets.isEmpty, targets.contains(where: { $0.retryQuota?.provesRecovery(usage.snapshot ?? UsageSnapshot(fiveHour: nil, weekly: nil, capturedAt: .distantPast, sourceFile: ""), after: $0.blockedAt) == false }) {
                if case .resume = plan.decision {
                    let reset = [usage.snapshot?.fiveHour?.resetsAt, usage.snapshot?.weekly?.resetsAt].compactMap { $0 }.filter { $0 > now }.max()
                    plan = NextAction(mode: .resume, date: reset, decision: .wait(reason: "等待额度恢复确认"), note: "等待额度恢复确认")
                }
            }
            return plan
        }
        var plan = automatic.map { checkedPlan(for: [$0]) }.min {
            ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture)
        } ?? checkedPlan(for: chosen)
        if automatic.isEmpty, chosen.contains(where: {
            let recovery = choices.recoveryDecisions?[$0.episodeKey]
            return recovery != nil && recovery?.phase != .responded
        }) {
            plan = checkedPlan(for: [])
            plan.needsRecoveryDecision = true
        }
        nextAction = plan
        decision = plan.decision
        nextNodeText = MenuSummary.build(plan: plan, usage: usage.snapshot, schedule: schedule, tasks: chosen,
            confirmations: execution.confirmations, now: now).statusText
        updateUsagePolling(at: now)
        let blockers = keepAliveBlockers()
        if !awaitingWindow {
            execution.observeKeepAlive(schedule: schedule, accountID: pingAccount, usage: keepAliveUsage,
                reason: execution.recordingFailure ?? blockers.first?.userMessage ?? (keepAlivePlan.note.isEmpty ? nil : L10n.text(keepAlivePlan.note)))
        }
        guard allowExecution else { return }
        // Original user tasks retain every quota/runtime/scan gate and take executor priority.
        if runtimeSaved, !usage.criticalRefreshPending, usage.hasReliableReading, usage.lastError == nil,
           sessions.hasScanned, sessions.detectionError == nil {
            let ready = automatic.filter { target in
                if case .resume = checkedPlan(for: [target]).decision { return true }
                return false
            }
            if !ready.isEmpty { startResume(tasks: ready) }
        }
        if blockers.isEmpty, case .ping = keepAlivePlan.decision {
            execution.ping(schedule: schedule, usage: keepAliveUsage, plannedAccountID: pingAccount,
                recheck: { [weak self, schedule] in
                    guard let self else { return (schedule, nil) }
                    return (self.schedule, self.currentKeepAliveUsage(accountID: pingAccount, at: self.now()))
                },
                blockers: { [weak self] in self?.keepAliveBlockers() ?? [.appStateUnavailable] })
        }
    }

    func keepAliveBlockers() -> [PingPreflightReason] {
        if !keepAliveEnabled { return [.keepAliveDisabled] }
        return execution.blocksKeepAlive(schedule: schedule, node: schedule.currentKeepAliveNode(at: now())) ? [.keeperBusy] : []
    }

    private func restoreRuntime() throws {
        let data = try Data(contentsOf: runtimeURL)
        let runtime = try JSONDecoder().decode(PendingRuntime.self, from: data)
        confirmed = runtime.confirmed
        accountBindings = runtime.accounts
        workspaceAtBlock = runtime.workspaces
        heldForPlan = runtime.held
        choices = runtime.choices ?? ResumeChoices()
        displayAccountID = runtime.displayAccountID ?? (Set(runtime.accounts.values).count == 1 ? runtime.accounts.values.first : nil)
        accountStates = runtime.accountStates ?? [:]
        pauseRegistry = runtime.pauseRegistry ?? runtime.confirmed
        savedRuntime = data
        runtimeReadFailed = false; runtimeHealthy = true
    }

    private func saveRuntime() -> Bool {
        guard !runtimeReadFailed else {
            recoveryReminderTasks = []
            let reason = "续跑状态无法读取，自动续跑已暂停。请到 Codex 手动继续任务。"
            decision = .wait(reason: reason)
            nextAction = NextAction(mode: .resume, date: nil, decision: .wait(reason: reason), note: reason)
            return false
        }
        let runtime = PendingRuntime(confirmed: confirmed, accounts: accountBindings, workspaces: workspaceAtBlock, held: heldForPlan, selected: nil, choices: choices, displayAccountID: displayAccountID, accountStates: accountStates, pauseRegistry: pauseRegistry)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        do {
            let data = try encoder.encode(runtime)
            if data != savedRuntime || !runtimeHealthy {
                try FileManager.default.createDirectory(at: runtimeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: runtimeURL, options: .atomic)
                savedRuntime = data
            }
            runtimeHealthy = true
            return true
        } catch {
            runtimeHealthy = false
            recoveryReminderTasks = []
            let reason = ResumePreflightReason.runtimeUnhealthy.userMessage
            decision = .wait(reason: reason)
            nextAction = NextAction(mode: .resume, date: nil, decision: .wait(reason: reason), note: reason)
            return false
        }
    }

    func resolveRecoveryDecision(_ choice: RecoveryChoice, for tasks: [BlockedSession]) {
        let keys = Set(tasks.filter { !execution.isContentLocked($0, accountID: displayAccountID) }.map(\.episodeKey))
        recompute(allowExecution: false)
        guard runtimeHealthy, defaults.bool(forKey: "enabled"), defaults.bool(forKey: "autoResume"), sessions.detectionError == nil else { return }
        guard choice != .now || execution.canStartResume else { return }
        let targets = selectedTasks.filter { keys.contains($0.episodeKey) && choices.recoveryDecisions?[$0.episodeKey] != nil }
        let previous = choices
        let resolved = targets.filter { choices.resolveRecoveryDecision(choice, for: $0) }
        for target in resolved {
            if choice == .plan { heldForPlan.insert(target.episodeKey) }
        }
        if choice == .now {
            // A durable preparation must exist before the choice can be consumed.
            let admitted = startResume(manual: true, tasks: resolved, commit: { admitted in
                for target in resolved where !admitted.contains(target.episodeKey) {
                    choices.recoveryDecisions?[target.episodeKey] = previous.recoveryDecisions?[target.episodeKey]
                }
                return saveRuntime()
            })
            if admitted.isEmpty { choices = previous }
        } else if !saveRuntime() { return }
        recompute(allowExecution: choice != .now)
    }

    func claimRecoveryReminder(for key: String) -> RecoveryDecision? {
        recompute(allowExecution: false)
        guard recoveryReminderTasks.contains(where: { $0.episodeKey == key }) else { return nil }
        choices.recoveryDecisions?[key]?.notification = .requested
        guard saveRuntime() else { return nil }
        recoveryReminderTasks.removeAll { $0.episodeKey == key }
        return choices.recoveryDecisions?[key]
    }

    func recoveryReminderIsCurrent(for key: String, phase: RecoveryDecision.Phase) -> Bool {
        recompute(allowExecution: false)
        guard defaults.bool(forKey: "enabled"), defaults.bool(forKey: "autoResume"), sessions.detectionError == nil,
              let target = selectedTasks.first(where: { $0.episodeKey == key }),
              UsageRecovery.hasAvailableQuota(for: target, usage: usage.snapshot, boundAccount: accountBindings[target.id], now: now()) else { return false }
        return choices.recoveryDecisions?[key]?.phase == phase && choices.recoveryDecisions?[key]?.notification == .requested
    }

    func finishRecoveryReminder(for key: String, phase: RecoveryDecision.Phase, delivered: Bool) {
        guard choices.recoveryDecisions?[key]?.phase == phase, choices.recoveryDecisions?[key]?.notification == .requested else { return }
        choices.recoveryDecisions?[key]?.notification = delivered ? .delivered : .unavailable
        _ = saveRuntime()
        recompute(allowExecution: false)
    }

    func openRecoveryDecisions(open: () -> Void) {
        recompute(allowExecution: false)
        open()
    }

    private func switchAccount(to account: String) {
        guard displayAccountID != account else { return }
        if let previous = displayAccountID {
            accountStates[previous] = AccountResumeRuntime(confirmed: confirmed, accounts: accountBindings,
                workspaces: workspaceAtBlock, held: heldForPlan, choices: choices, pauses: pauseRegistry)
            let state = accountStates[account]
            confirmed = state?.confirmed ?? [:]; accountBindings = state?.accounts ?? [:]
            workspaceAtBlock = state?.workspaces ?? [:]; heldForPlan = state?.held ?? []
            choices = state?.choices ?? ResumeChoices(); pauseRegistry = state?.pauses ?? [:]
            naturalRecoveries.removeAll(); recoveryReminderTasks = []
        }
        displayAccountID = account
    }

    var visibleOperations: [ResumeOperation] {
        execution.operations.values.filter { $0.accountID == displayAccountID && !(choices.ignoredEpisodes?.contains($0.target.episodeKey) ?? false) }
            .sorted { $0.actionAt > $1.actionAt }
    }
    var currentOperations: [ResumeOperation] {
        let resumedActions = Dictionary(execution.operations.values.compactMap { operation -> (String, Date)? in
            guard let account = operation.accountID, account == displayAccountID,
                  let respondedAt = operation.respondedAt, respondedAt >= operation.actionAt else { return nil }
            return (operation.target.id, operation.actionAt)
        }, uniquingKeysWith: max)
        let latest = Dictionary(grouping: visibleOperations, by: { $0.target.episodeKey }).values.compactMap { group in group.max { $0.actionAt < $1.actionAt } }.filter { operation in
            if operation.queuedSubmission != nil, operation.protectsThread, operation.respondedAt == nil { return true }
            if operation.phase == .notSubmitted, let newer = resumedActions[operation.target.id], newer > operation.actionAt { return false }
            return !blockedSessions.contains { $0.id == operation.target.id && $0.episodeKey != operation.target.episodeKey && $0.blockedAt > operation.actionAt }
        }
        let active = latest.filter { operation in
            if operation.needsManualContinuation { return !(choices.readManualEvents?.contains(operation.id) ?? false) }
            if operation.phase == .checking, !operation.protectsThread { return false }
            if operation.phase == .stopped, operation.respondedAt == nil {
                return operation.terminal != .quotaStopped || !blockedSessions.contains { $0.id == operation.target.id && $0.episodeKey != operation.target.episodeKey }
            }
            return [.preparing, .sending, .confirming, .checking, .notSubmitted].contains(operation.phase)
        }
        let batches = Set(active.map(\.batchID))
        return latest.filter { batches.contains($0.batchID) }.sorted { $0.actionAt < $1.actionAt }
    }
    func taskOperations(ids: Set<String>?) -> [ResumeOperation] {
        guard let ids else { return currentOperations }
        return Dictionary(grouping: visibleOperations.filter { ids.contains($0.id) }, by: { $0.target.episodeKey })
            .values.compactMap { $0.max { $0.actionAt < $1.actionAt } }.sorted { $0.actionAt < $1.actionAt }
    }
    func ignoreEpisode(_ task: BlockedSession) -> Bool {
        guard !runtimeReadFailed else { return false }
        let previous = choices
        if choices.ignoredEpisodes == nil { choices.ignoredEpisodes = [] }
        choices.ignoredEpisodes?.insert(task.episodeKey)
        choices.recoveryDecisions?.removeValue(forKey: task.episodeKey)
        guard saveRuntime() else { choices = previous; return false }
        recompute()
        return true
    }
    func markManualEventsRead(_ ids: Set<String>) {
        let readable = visibleOperations.filter { ids.contains($0.id) && $0.needsManualContinuation }.map(\.id)
        guard !readable.isEmpty else { return }
        let previous = choices
        if choices.readManualEvents == nil { choices.readManualEvents = [] }
        choices.readManualEvents?.formUnion(readable)
        guard saveRuntime() else { choices = previous; return }
        recompute(allowExecution: false)
    }
    func retry(_ task: BlockedSession) {
        guard execution.canStartResume, defaults.bool(forKey: "autoResume"), !execution.hasAttempted(task, accountID: displayAccountID),
              selectedTasks.contains(where: { $0.episodeKey == task.episodeKey }) else { return }
        startResume(manual: true, tasks: [task])
    }
    func planExplanation(for task: BlockedSession) -> String? {
        guard enabled, automaticResumeEnabled, selectedTasks.contains(where: { $0.episodeKey == task.episodeKey }) else { return nil }
        guard choices.recoveryDecisions?[task.episodeKey] == nil || choices.recoveryDecisions?[task.episodeKey]?.phase == .responded else { return nil }
        if let operation = execution.latestOperation(for: task, accountID: displayAccountID), operation.phase == .notSubmitted,
           operation.manual != true, !operation.blocksAutomaticRetry {
            return L10n.text("条件恢复后自动重试")
        }
        // The shared main plan already provides its time; no duplicate promise in the task card.
        return nil
    }
    var authenticatedAccountID: String? { authenticationAccountID }
    var enabled: Bool { defaults.bool(forKey: "enabled") }
    var keepAliveEnabled: Bool { defaults.object(forKey: "keepAliveEnabled") as? Bool ?? true }
    private var capturesWorkspaceChanges: Bool {
        enabled && (defaults.object(forKey: "resumeWorkspaceReminder") as? Bool ?? true)
    }
    var pendingStateFailure: String? {
        guard !runtimeHealthy else { return nil }
        return runtimeReadFailed ? L10n.text("续跑状态无法读取，自动续跑已暂停。请到 Codex 手动继续任务。") : ResumePreflightReason.runtimeUnhealthy.userMessage
    }
    var automaticResumeEnabled: Bool { defaults.bool(forKey: "autoResume") }
    var defaultResumeMessage: String { ResumeMessagePreferences.current(defaults: defaults) }

    var resetDate: Date? { usage.snapshot?.nextResetDate(at: now()) }

    static let dayClockFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"; return f }()

}


private struct PendingRuntime: Codable {
    var confirmed: [String: BlockedSession]
    var accounts: [String: String]
    var workspaces: [String: String]
    var held: Set<String>
    var selected: String?
    var choices: ResumeChoices?
    var displayAccountID: String? = nil
    var accountStates: [String: AccountResumeRuntime]? = nil
    var pauseRegistry: [String: BlockedSession]? = nil
}

private struct AccountResumeRuntime: Codable {
    var confirmed: [String: BlockedSession]
    var accounts: [String: String]
    var workspaces: [String: String]
    var held: Set<String>
    var choices: ResumeChoices
    var pauses: [String: BlockedSession]
}
