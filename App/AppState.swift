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
    private var accountBindings: [String: String] = [:]
    private var ticker: Timer?
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()

    init(provider: UsageProvider = AppServerUsageProvider(), defaults: UserDefaults = .standard,
         runtimeURL: URL? = nil, codexHome: URL = CodexEnvironment.home,
         execution: ExecutionCoordinator? = nil, startMonitoring: Bool = true, now: @escaping () -> Date = Date.init,
         diagnoseScheduling: Bool = ProcessInfo.processInfo.arguments.contains("--diagnose-scheduling"),
         push: UsagePushStream? = nil) {
        self.defaults = defaults
        self.codexHome = codexHome
        monitoring = startMonitoring
        self.now = now
        self.diagnoseScheduling = diagnoseScheduling
        self.monitorsAutomatically = startMonitoring
        self.runtimeURL = runtimeURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CodexKeeper/pending-runtime.json")
        usage = UsageObserver(codexHome: codexHome, provider: provider, logURL: self.runtimeURL.deletingLastPathComponent().appendingPathComponent("usage-transitions.jsonl"), now: now, push: push)
        tokenHistory = TokenUsageHistoryObserver(home: codexHome, support: self.runtimeURL.deletingLastPathComponent())
        self.execution = execution ?? ExecutionCoordinator(provider: provider, defaults: defaults,
            ledgerURL: self.runtimeURL.deletingLastPathComponent().appendingPathComponent("resume-attempts.json"), codexHome: codexHome, now: now)
        sessions = SessionWatcher(codexHome: codexHome, worker: self.execution.scanWorker)
        schedule = ScheduleEngine(anchorMinutes: defaults.object(forKey: "dailyAnchorMinutes") as? Int ?? 480)
        guard self.execution.ownsExecutionLock else { runtimeHealthy = false; runtimeReadFailed = true; return }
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
        self.execution.onPingFinished = { [weak self] in self?.requestAutomaticRefresh(source: "execution_finished") }
        self.execution.$running.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.recompute(allowExecution: false)
        }.store(in: &cancellables)
        monitoringSettings = settingsFingerprint()
        environmentDay = Calendar.current.startOfDay(for: now())
        sessions.setTaskDiscovery(automaticResumeEnabled)
        updateWatchList()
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
        if sessions.discoversTasks != automaticResumeEnabled {
            sessions.setTaskDiscovery(automaticResumeEnabled)
            updateWatchList()
            if enabled { sessions.refresh() }
        }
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

    var availableTasks: [BlockedSession] { blockedSessions.filter { !execution.hasAttempted($0, accountID: displayAccountID) } }
    var selectedTasks: [BlockedSession] { choices.selected(availableTasks) }

    @discardableResult func setSelected(_ task: BlockedSession, _ selected: Bool) -> Bool {
        guard !runtimeReadFailed, let current = availableTasks.first(where: { $0.episodeKey == task.episodeKey }),
              !execution.isContentLocked(task, accountID: displayAccountID) else { return false }
        if selected, choices.disabledEpisodes.contains(current.episodeKey), let reset = current.recoveryDeadline, reset <= now() {
            recompute(allowExecution: false)
            return false
        }
        let previous = choices
        if selected { choices.disabledEpisodes.remove(task.episodeKey) }
        else { choices.disable([task]) }
        guard saveRuntime() else { choices = previous; return false }
        recompute()
        return true
    }
    func setMessageMode(_ task: BlockedSession, _ mode: ResumeMessageMode) {
        guard mode != .fixed, !runtimeReadFailed, availableTasks.contains(where: { $0.episodeKey == task.episodeKey }),
              !execution.isContentLocked(task, accountID: displayAccountID) else { return }
        if choices.messageModes == nil { choices.messageModes = [:] }
        choices.messageModes?[task.episodeKey] = mode
        choices.messages.removeValue(forKey: task.episodeKey)
        recompute()
    }
    var cancellationPlan: (resume: Date, keepAlive: Date?)? {
        let now = now()
        guard !execution.running, defaults.bool(forKey: "enabled"),
              let plan = nextAction, plan.mode == .resume, let resume = plan.date,
              usage.snapshot?.isFresh(at: now) == true else { return nil }
        let alternative = DecisionEngine(schedule: schedule).plan(now: now, enabled: true, keepAliveEnabled: keepAliveEnabled,
            autoResume: false, usage: usage.snapshot, blocked: [])
        return (resume, alternative.date)
    }

    func useKeepAlive(for tasks: [BlockedSession]) {
        guard !runtimeReadFailed else { return }
        let keys = Set(tasks.map(\.episodeKey))
        let previous = choices
        choices.disable(selectedTasks.filter { keys.contains($0.episodeKey) && !execution.isContentLocked($0, accountID: displayAccountID) })
        guard saveRuntime() else { choices = previous; return }
        recompute()
    }
    func refresh(manual: Bool = false, source: String = "manual") {
        guard enabled, execution.ownsExecutionLock else { return }
        if source == "menu_open" {
            guard !usage.pushHealthy, !usage.refreshing else { return }
            if let last = usage.lastRefreshStartedAt, now().timeIntervalSince(last) < 15 { return }
            usage.refresh(source: source)
            return
        }
        synchronizeMonitoring()
        if manual, runtimeReadFailed { try? restoreRuntime() }
        if manual && (source == "button" || source == "manual") { tokenHistory.refreshNow() }
        else { tokenHistory.refreshIfDue() }
        usage.refresh(manual: manual, source: source); sessions.refresh(); recompute(source: source)
    }

    func environmentChanged(source: String = "environment", invalidateKeepAlive: Bool = true) {
        guard execution.ownsExecutionLock else { return }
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
        guard enabled, execution.ownsExecutionLock else { return }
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
        ["enabled", "autoResume", "dailyAnchorMinutes", "earlyRecoveryPolicy",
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

    private func hasBoundAccount(_ task: BlockedSession) -> Bool {
        guard sessions.hasScanned, sessions.discoversTasks, let account = displayAccountID, accountBindings[task.id] == account,
              let session = sessions.sessions.first(where: { $0.id == task.id }) else { return false }
        return !session.accountConflict && (session.indexedAccountID ?? session.creatorAccountID ?? account) == account
    }

    private var automaticResumeCandidates: [BlockedSession] {
        selectedTasks.filter {
            hasBoundAccount($0) && execution.latestOperation(for: $0, accountID: accountBindings[$0.id])?.blocksAutomaticRetry != true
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

    private func retryUsage(_ reading: UsageSnapshot?) -> UsageSnapshot? {
        guard !usage.criticalRefreshPending, let reading,
              (usage.displaySnapshot?.capturedAt ?? .distantPast) <= reading.capturedAt else { return nil }
        return reading
    }

    private func unconfirmedKeepAliveAt(for accountID: String?) -> Date? {
        guard let accountID, let result = execution.pingResults.last(where: { $0.accountID == accountID }),
              [.windowPending, .unknown].contains(result.outcome), now() <= result.deadline else { return nil }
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
            recoveryDates: availableTasks.flatMap { [$0.fiveHourResetAt, $0.weeklyResetAt].compactMap { $0 } },
            pushHealthy: usage.pushHealthy)
        usage.setPolling(policy, retryOpportunity: usageRetryOpportunity(at: now))
    }

    private var pauses: [String: BlockedSession] {
        Dictionary(uniqueKeysWithValues: blockedSessions.map { ($0.id, $0) })
    }

    private func updateWatchList() {
        sessions.ignoredPauses = pauses.filter { choices.disabledEpisodes.contains($0.value.episodeKey) }
        sessions.watchedIDs = execution.busyThreadIDs
        if automaticResumeEnabled {
            sessions.watchedIDs.formUnion(choices.selected(blockedSessions).map(\.id))
            sessions.watchedIDs.formUnion(sessions.sessions.filter(\.taskRunning).map(\.id))
        }
        sessions.watchedPaths = execution.protectedPaths
    }

    private func updatePauses(at now: Date) {
        guard sessions.hasScanned else { return }
        let activities = Dictionary(sessions.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let previous = pauses
        var updated = previous.filter { id, target in
            guard sessions.detectionError == nil else { return true }
            guard let session = activities[id] else { return true }
            return !session.taskRunning && [session.lastUserMessageAt, session.lastTaskStartedAt, session.lastAbortedAt,
                session.lastAssistantMessageAt].compactMap { $0 }.allSatisfy { $0 <= target.blockedAt }
        }
        for raw in BlockedSessionDetector.detect(in: sessions.sessions) {
            guard let session = activities[raw.id], !accountStates.contains(where: { account, state in
                guard account != displayAccountID, state.accounts[raw.id] == account, let other = state.confirmed[raw.id] else { return false }
                return raw.stabilized(from: other).episodeKey == other.episodeKey
            }) else { continue }
            let old = previous[raw.id]
            var target = raw.stabilized(from: old)
            let key = target.episodeKey
            // A disabled key without a pending row is a finished pause, even on a full rescan.
            if old?.episodeKey != key && choices.disabledEpisodes.contains(key) { continue }
            let owner = session.indexedAccountID ?? session.creatorAccountID
            let existing = old?.episodeKey == key ? accountBindings[raw.id] : nil
            if old?.episodeKey != key { accountBindings.removeValue(forKey: raw.id) }
            if let owner, !owner.isEmpty, owner != displayAccountID, existing == nil, displayAccountID != nil {
                updated.removeValue(forKey: raw.id)
                continue
            }
            if !session.accountConflict, let account = displayAccountID, (existing ?? owner) == account,
               owner == nil || owner == account, sessions.detectionError == nil {
                accountBindings[raw.id] = account
            }
            if target.retryQuota == nil, let turn = raw.stoppedTurnID,
               let attempt = execution.operations.values.filter({ $0.target.id == raw.id && $0.accountID == displayAccountID &&
                   $0.terminal == .quotaStopped && $0.turnID == turn }).max(by: { $0.actionAt < $1.actionAt }),
               key != attempt.target.episodeKey { target.retryQuota = attempt.quotaBefore }
            updated[raw.id] = target
        }
        blockedSessions = updated.values.map { target in
            // A newly exhausted window after a missed reset cannot extend the old opt-out.
            if choices.disabledEpisodes.contains(target.episodeKey), let reset = target.recoveryDeadline, reset <= now { return target }
            return target.withRecoveryEvidence(from: previous[target.id], usage: usage.snapshot,
                boundAccount: accountBindings[target.id], now: now)
        }.sorted { $0.blockedAt > $1.blockedAt }
    }

    private func finishDisabledPauses(at now: Date, early: Set<String>) {
        let live = usage.hasReliableReading && !usage.criticalRefreshPending && usage.lastError == nil ? usage.snapshot : nil
        let finished = blockedSessions.filter { task in
            let key = task.episodeKey
            guard choices.disabledEpisodes.contains(key) else { return false }
            if let reset = task.recoveryDeadline, reset <= now { return true }
            guard UsageRecovery.hasAvailableQuota(for: task, usage: live, boundAccount: accountBindings[task.id], now: now) else { return false }
            return task.recoveryDeadline == nil || early.contains(key) || naturalRecoveries.contains(key) ||
                choices.recoveryDecisions?[key] != nil || heldForPlan.contains(key)
        }
        if !finished.isEmpty {
            let ids = Set(finished.map(\.id))
            blockedSessions.removeAll { ids.contains($0.id) }
            for id in ids { accountBindings.removeValue(forKey: id) }
        }
        guard !finished.isEmpty || (automaticResumeEnabled && sessions.hasScanned && sessions.detectionError == nil) else { return }
        let current = Set(blockedSessions.map(\.episodeKey))
        choices.messageModes = choices.messageModes?.filter { current.contains($0.key) }
        choices.messages = choices.messages.filter { current.contains($0.key) }
        choices.recoveryDecisions = choices.recoveryDecisions?.filter { current.contains($0.key) }
        naturalRecoveries.formIntersection(current)
        heldForPlan.formIntersection(current)
    }

    private func observeRecovery(_ snapshot: UsageSnapshot?) -> Set<String> {
        defer { previousUsage = snapshot }
        guard let new = snapshot else { return [] }
        var early = Set<String>()
        let passive = usage.verifiedPassiveRecovery(at: now())
        for task in blockedSessions {
            let account = accountBindings[task.id]
            guard UsageRecovery.hasAvailableQuota(for: task, usage: new, boundAccount: account, now: now()) else { continue }
            if let old = previousUsage, old.capturedAt > task.blockedAt {
                if UsageRecovery.isNatural(from: old, to: new, now: now()) {
                    naturalRecoveries.insert(task.episodeKey)
                } else if UsageRecovery.isEarlyAfterQuotaStop(task, from: old, usage: new, boundAccount: account, now: now()) {
                    early.insert(task.episodeKey)
                }
            }
            guard let evidence = passive, evidence.before.capturedAt > task.blockedAt,
                  evidence.after.capturedAt > evidence.before.capturedAt else { continue }
            let exhausted = [evidence.before.fiveHour, evidence.before.weekly].compactMap { $0 }.filter { $0.usedPercent >= 100 }
            guard let reset = exhausted.map(\.resetsAt).max() else { continue }
            if evidence.before.capturedAt < reset, reset.timeIntervalSince(evidence.before.capturedAt) <= 90,
               evidence.after.capturedAt >= reset, evidence.after.capturedAt.timeIntervalSince(reset) <= 90 {
                naturalRecoveries.insert(task.episodeKey)
            } else if reset.timeIntervalSince(evidence.after.capturedAt) > 90 {
                early.insert(task.episodeKey)
            }
        }
        return early
    }

    private func hasConfirmedRecovery(for target: BlockedSession) -> Bool {
        naturalRecoveries.contains(target.episodeKey) || UsageRecovery.canResumeAfterScheduledReset(target,
            usage: usage.snapshot, boundAccount: accountBindings[target.id], now: now())
    }

    @discardableResult private func startResume(manual: Bool = false, tasks: [BlockedSession]? = nil,
                                               commit: (Set<String>) -> Bool = { _ in true }) -> Set<String> {
        let chosen = (tasks ?? selectedTasks).filter(hasBoundAccount)
        let keys = Set(chosen.map(\.episodeKey))
        let requests = chosen.map { target in
            ResumeRequest(target: target,
                prompt: choices.message(for: target, default: ResumeMessagePreferences.current(defaults: defaults)),
                accountID: accountBindings[target.id], messageMode: choices.mode(for: target),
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
            if !hasBoundAccount(expected.target) { reasons.append(.accountUnconfirmed) }
            if choices.mode(for: expected.target) != expected.messageMode { reasons.append(.messageModeChanged) }
            if choices.message(for: expected.target, default: ResumeMessagePreferences.current(defaults: defaults)) != expected.prompt { reasons.append(.promptChanged) }
        } else if !reasons.contains(.selectionChanged) { reasons.append(.selectionChanged) }
        let recovery = choices.recoveryDecisions?[key]
        if manual ? (recovery != nil && recovery?.phase != .responded) : recovery != nil { reasons.append(.recoveryChoiceChanged) }
        return reasons
    }

    func recompute(allowExecution: Bool = true, source: String = "state") {
        guard execution.ownsExecutionLock else { return }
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
        if automaticResumeEnabled {
            let trustedBindings = accountBindings
            updatePauses(at: now)
            execution.restoreLegacyEvidence(for: blockedSessions, boundAccounts: trustedBindings)
        }
        if automaticResumeEnabled, runtimeHealthy, sessions.hasScanned, sessions.detectionError == nil,
           !usage.criticalRefreshPending, usage.hasReliableReading, usage.lastError == nil,
           let snapshot = usage.snapshot, snapshot.isFresh(at: now) {
            for target in selectedTasks where choices.recoveryDecisions?[target.episodeKey]?.phase == .responded &&
                accountBindings[target.id] == snapshot.accountID && target.identityUncertain != true {
                execution.restoreUnsubmittedChoice(for: target, accountID: accountBindings[target.id])
            }
        }
        let early = automaticResumeEnabled && sessions.hasScanned ? observeRecovery(usage.snapshot) : []
        finishDisabledPauses(at: now, early: early)
        updateWatchList()
        let earlyPolicy = defaults.string(forKey: "earlyRecoveryPolicy") ?? "ask"
        let candidates = automaticResumeEnabled ? automaticResumeCandidates : []
        if enabled, automaticResumeEnabled, sessions.hasScanned, sessions.detectionError == nil {
            for target in candidates {
                let key = target.episodeKey
                guard !heldForPlan.contains(key), choices.recoveryDecisions?[key]?.phase != .responded else { continue }
                if hasConfirmedRecovery(for: target) {
                    choices.recoveryDecisions?.removeValue(forKey: key)
                } else if early.contains(key) || choices.recoveryDecisions?[key] != nil {
                    switch EarlyRecoveryPolicy(rawValue: earlyPolicy) ?? .ask {
                    case .ask: choices.requestRecoveryDecision(for: target, now: now)
                    case .immediately:
                        choices.recoveryDecisions?.removeValue(forKey: key)
                        naturalRecoveries.insert(key)
                    case .keepPlan:
                        choices.recoveryDecisions?.removeValue(forKey: key)
                        heldForPlan.insert(key)
                    }
                }
            }
        }
        let runtimeSaved = saveRuntime()
        let reminders = runtimeSaved && defaults.bool(forKey: "enabled") && defaults.bool(forKey: "autoResume") && sessions.detectionError == nil ? candidates.filter {
            choices.recoveryDecisions?[$0.episodeKey]?.phase == .waitingForChoice &&
            choices.recoveryDecisions?[$0.episodeKey]?.notification == .pending &&
            UsageRecovery.hasAvailableQuota(for: $0, usage: usage.snapshot, boundAccount: accountBindings[$0.id], now: now)
        } : []
        if recoveryReminderTasks != reminders { recoveryReminderTasks = reminders }
        let chosen = defaults.bool(forKey: "autoResume") && runtimeSaved && sessions.detectionError == nil ? candidates : []
        let automatic = chosen.filter { choices.recoveryDecisions?[$0.episodeKey] == nil }
        let engine = DecisionEngine(schedule: schedule)
        let awaitingWindow = unconfirmedKeepAliveAt(for: pingAccount).map { $0 >= (keepAliveWindowReading?.latestEvidenceAt ?? .distantPast) } ?? false
        var keepAlivePlan = engine.plan(now: now, enabled: enabled, keepAliveEnabled: keepAliveEnabled, autoResume: false,
            usage: keepAliveUsage, blocked: [])
        if enabled && keepAliveEnabled {
            if awaitingWindow {
                keepAlivePlan = NextAction(mode: .keepAlive, date: nil, decision: .wait(reason: "等待额度同步"), note: "等待额度同步")
            } else if case .ping = keepAlivePlan.decision, let node = schedule.currentKeepAliveNode(at: now),
                      execution.hasAttemptedKeepAlive(node: node, accountID: pingAccount, schedule: schedule),
                      execution.retryablePing(node: node, accountID: pingAccount, usage: retryUsage(keepAliveUsage), at: now) == nil {
                keepAlivePlan = NextAction(mode: .keepAlive, date: schedule.nextKeepAliveNode(after: now),
                    decision: .wait(reason: "等待下一可行计划节点"), note: "")
            }
        }
        func checkedPlan(for targets: [BlockedSession]) -> NextAction {
            guard !targets.isEmpty else { return keepAlivePlan }
            var plan = engine.plan(now: now, enabled: enabled, keepAliveEnabled: keepAliveEnabled, autoResume: defaults.bool(forKey: "autoResume"),
                usage: usage.snapshot, blocked: targets,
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
            if !targets.isEmpty, targets.contains(where: { $0.retryQuota?.provesRecovery(usage.snapshot ?? UsageSnapshot(fiveHour: nil, weekly: nil, capturedAt: .distantPast, sourceFile: ""), for: $0) == false }) {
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
                    let latest = self.currentKeepAliveUsage(accountID: pingAccount, at: self.now())
                    if let node = schedule.currentKeepAliveNode(at: now), self.execution.hasAttemptedKeepAlive(node: node, accountID: pingAccount, schedule: schedule) {
                        return (self.schedule, self.retryUsage(latest))
                    }
                    return (self.schedule, latest)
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
        blockedSessions = Array(runtime.current.values)
        accountBindings = runtime.accounts
        heldForPlan = runtime.held
        choices = runtime.choices ?? ResumeChoices()
        displayAccountID = runtime.displayAccountID ?? (Set(runtime.accounts.values).count == 1 ? runtime.accounts.values.first : nil)
        accountStates = runtime.accountStates ?? [:]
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
        let runtime = PendingRuntime(confirmed: pauses, accounts: accountBindings, held: heldForPlan, choices: choices, displayAccountID: displayAccountID, accountStates: accountStates)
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
        } else if !saveRuntime() {
            choices = previous
            heldForPlan.subtract(resolved.map(\.episodeKey))
            return
        }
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
            accountStates[previous] = AccountResumeRuntime(confirmed: pauses, accounts: accountBindings,
                held: heldForPlan, choices: choices)
            let state = accountStates.removeValue(forKey: account)
            blockedSessions = Array((state?.current ?? [:]).values)
            accountBindings = state?.accounts ?? [:]
            heldForPlan = state?.held ?? []
            choices = state?.choices ?? ResumeChoices()
            naturalRecoveries.removeAll(); recoveryReminderTasks = []
        }
        displayAccountID = account
    }

    var visibleOperations: [ResumeOperation] {
        execution.operations.values.filter { $0.accountID == displayAccountID }
            .sorted { $0.actionAt > $1.actionAt }
    }
    var currentOperations: [ResumeOperation] {
        let resumedActions = Dictionary(execution.operations.values.compactMap { operation -> (String, Date)? in
            guard let account = operation.accountID, account == displayAccountID,
                  let respondedAt = operation.respondedAt, respondedAt >= operation.actionAt else { return nil }
            return (operation.target.id, operation.actionAt)
        }, uniquingKeysWith: max)
        let latest = Dictionary(grouping: visibleOperations, by: { $0.target.episodeKey }).values.compactMap { group in group.max { $0.actionAt < $1.actionAt } }.filter { operation in
            if operation.phase == .notSubmitted, choices.disabledEpisodes.contains(operation.target.episodeKey),
               !blockedSessions.contains(where: { $0.episodeKey == operation.target.episodeKey }) { return false }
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
    var pendingStateFailure: String? {
        guard execution.ownsExecutionLock else { return execution.recordingFailure }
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
    var held: Set<String>
    var choices: ResumeChoices?
    var displayAccountID: String? = nil
    var accountStates: [String: AccountResumeRuntime]? = nil
    var pauseRegistry: [String: BlockedSession]? = nil
    var current: [String: BlockedSession] { mergePauses(confirmed, pauseRegistry) }
}

private struct AccountResumeRuntime: Codable {
    var confirmed: [String: BlockedSession]
    var accounts: [String: String]
    var held: Set<String>
    var choices: ResumeChoices
    var pauses: [String: BlockedSession]? = nil
    var current: [String: BlockedSession] { mergePauses(confirmed, pauses) }
}

private func mergePauses(_ confirmed: [String: BlockedSession], _ legacy: [String: BlockedSession]?) -> [String: BlockedSession] {
    confirmed.merging(legacy ?? [:]) { known, raw in
        known.episodeKey == raw.episodeKey ? known : raw
    }
}
