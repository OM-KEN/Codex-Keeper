import Foundation

/// One primary message; quota and controls stay secondary.
struct MenuSummary {
    var badge = ""
    var eyebrow = ""
    var headline = ""
    var action = ""
    var note = ""
    var error = ""
    var warning = ""
    var hasStatusIssue = false
    var isTime = false
    var isSyncing = false
    var isRefreshing = false
    var refreshMessage = ""
    var quotas: [MenuQuota] = []
    var quotaAccountID: String?
    var tasks: [String] = []
    var taskCount = 0
    var taskProgress = ""
    var tasksNeedAttention = false
    var timeline: [MenuTimelinePoint] = []
    var statusDatePrefix = ""
    var reminderTitle = ""
    var reminderBody = ""

    mutating func applyRecoveryReminder(tasks: [BlockedSession], choices: ResumeChoices, enabled: Bool = true, autoResume: Bool = true) {
        reminderTitle = ""; reminderBody = ""
        guard enabled, autoResume else { return }
        let pending = choices.selected(tasks).compactMap { task -> (BlockedSession, RecoveryDecision)? in
            choices.recoveryDecisions?[task.episodeKey].flatMap { $0.phase == .responded ? nil : (task, $0) }
        }.sorted { $0.0.blockedAt > $1.0.blockedAt }
        guard let first = pending.first else { return }
        reminderTitle = pending.count == 1 ? L10n.text("有暂停的任务等你处理") : L10n.format("有%d个暂停的任务等你处理", pending.count)
        reminderBody = first.0.displayName + "\n" + first.1.message
    }

    var statusText: String {
        if isTime { return [statusDatePrefix, headline].filter { !$0.isEmpty }.joined(separator: " ") }
        if headline == "等待续跑决定" { return L10n.text("待决定") }
        if headline == "待同步" { return L10n.text("待同步") }
        if isSyncing { return L10n.text("同步中") }
        return "–"
    }
    var statusQuota: MenuQuota? { quotas.first { $0.name == "5小时" } }
    mutating func applyIssues(usageError: String?, sessionError: String?, executionFailure: String?, executionAction: String,
                             usageErrorIsTransient: Bool = false, executionFailureIsCurrent: Bool = false) {
        error = [sessionError.map { _ in L10n.text("任务读取失败，请打开 Codex 后刷新。") }, usageError].compactMap { $0 }.joined(separator: "\n")
        hasStatusIssue = sessionError != nil || (usageError != nil && !usageErrorIsTransient)
        if let executionFailure {
            let previous = L10n.format("上次%@失败：%@", L10n.text(executionAction), executionFailure)
            note = [note, previous].filter { !$0.isEmpty }.joined(separator: "\n")
            if executionFailureIsCurrent { warning = previous }
        }
    }
    mutating func applyUsageRefreshState(refreshing: Bool, error: String?) {
        if isSyncing {
            headline = refreshing ? "正在同步" : "待同步"
            action = ""; isSyncing = refreshing
        }
        if error != nil {
            let syncNote = refreshing ? "正在重新同步额度…" : "正在自动重试额度读取。"
            note = [note, syncNote].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }
    var statusSymbol: String {
        if headline == "已停用" { return "pause.circle" }
        if hasStatusIssue || (!warning.isEmpty && warning != L10n.text("正在确认中")) { return "exclamationmark.circle" }
        if isSyncing || headline == "待同步" { return "arrow.triangle.2.circlepath" }
        switch action.isEmpty ? headline : action {
        case "保持活动", "正在保活", "正在确认中": return "waveform.path.ecg"
        case "自动继续", "正在继续": return "paperplane"
        case "额度重置": return "arrow.clockwise.circle.fill"
        default: return "clock"
        }
    }
}

struct MenuTimelinePoint {
    enum Kind { case start, keepAliveNotNeeded, reset, keepAlive, resume, scheduled, completedKeepAlive, completedResume, resumeRecord, pingRecord }
    let date: Date
    let time: String
    let day: String
    let label: String
    let kind: Kind
    let solidBefore: Bool
    var operationIDs: Set<String> = []
    var pingResult: PingNodeResult? = nil
    var timeLabel: String { [day, time].filter { !$0.isEmpty }.joined(separator: " ") }
    var symbol: String {
        switch kind {
        case .start, .keepAliveNotNeeded: return "circle.fill"
        case .reset: return "arrow.clockwise.circle.fill"
        case .keepAlive: return "waveform.path.ecg"
        case .resume: return "paperplane"
        case .scheduled: return "circle"
        case .resumeRecord: return "text.bubble"
        case .pingRecord: return pingResult?.succeeded == true ? "checkmark.circle.fill" : "info.circle"
        case .completedKeepAlive, .completedResume: return "checkmark.circle.fill"
        }
    }
    var isHistory: Bool { [.completedKeepAlive, .completedResume, .resumeRecord, .pingRecord].contains(kind) }
    var isAction: Bool { [.keepAlive, .resume].contains(kind) }
}

struct MenuQuota: Identifiable {
    enum StatusLevel { case normal, critical }
    let name: String
    let remaining: Double
    let detail: String
    var isBlockedByWeeklyLimit = false
    var id: String { name }
    var barRemaining: Double { remaining.rounded() <= 0 ? 0 : max(0, min(100, remaining)) }
    var statusLevel: StatusLevel {
        isBlockedByWeeklyLimit || remaining.rounded() <= 10 ? .critical : .normal
    }
}

/// Remembers only visible bar lengths; quota labels always use the newest reading.
struct MenuQuotaPresentation {
    private(set) var quotas: [MenuQuota] = []
    private(set) var displayedRemaining: [String: Double] = [:]
    private(set) var animatesChanges = false
    private var accountID: String?
    private var lastSeen: [String: Double] = [:]
    private var isOpen = false
    private var isVisible = false

    private var currentRemaining: [String: Double] {
        Dictionary(uniqueKeysWithValues: quotas.map { ($0.id, $0.barRemaining) })
    }

    mutating func update(quotas: [MenuQuota], accountID: String?) {
        let changedAccount = self.accountID != accountID
        if changedAccount { lastSeen = [:] }
        self.accountID = accountID
        self.quotas = quotas
        let ids = Set(quotas.map(\.id))
        lastSeen = lastSeen.filter { ids.contains($0.key) }
        displayedRemaining = isVisible ? currentRemaining :
            Dictionary(uniqueKeysWithValues: quotas.map { ($0.id, lastSeen[$0.id] ?? $0.barRemaining) })
        animatesChanges = isVisible && !changedAccount
        if isVisible { lastSeen = displayedRemaining }
    }

    mutating func menuWillOpen() {
        isOpen = true
        isVisible = false
        animatesChanges = false
    }

    mutating func menuBecameVisible() {
        guard isOpen else { return }
        isVisible = true
        animatesChanges = displayedRemaining != currentRemaining
        displayedRemaining = currentRemaining
        lastSeen = displayedRemaining
    }

    mutating func menuDidClose() {
        isOpen = false
        isVisible = false
        animatesChanges = false
    }
}

private func menuPlanCycleStart(schedule: ScheduleEngine, now: Date) -> Date {
    let anchor = schedule.nodes(on: now)[0]
    guard now < anchor else { return anchor }
    let previousDay = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
    return schedule.nodes(on: previousDay)[0]
}

/// A reset is a fact from two online readings. It never changes the execution schedule.
struct MenuReset {
    let date: Date
    let early: Bool
    var label: String { early ? "发现重置" : "已重置" }

    static func confirmed(from old: UsageSnapshot, to new: UsageSnapshot) -> MenuReset? {
        guard old.accountID == new.accountID, new.capturedAt > old.capturedAt else { return nil }
        let tolerance = ScheduleEngine.alignmentTolerance
        var normal: Date?
        if let before = old.weekly, let after = new.weekly, before.windowMinutes == 10080,
           after.windowMinutes == before.windowMinutes, before.usedPercent > 0, after.usedPercent == 0,
           before.resetsAt > old.capturedAt, after.resetsAt > new.capturedAt,
           after.resetsAt.timeIntervalSince(before.resetsAt) > tolerance {
            if before.resetsAt.timeIntervalSince(new.capturedAt) > tolerance {
                return MenuReset(date: new.capturedAt, early: true)
            }
            if before.resetsAt <= new.capturedAt { normal = before.resetsAt }
        }
        if let before = old.fiveHour, old.activeFiveHourWindow == true, before.windowMinutes == 300,
           let after = new.fiveHour, after.windowMinutes == 300,
           after.resetsAt.timeIntervalSince(before.resetsAt) > tolerance {
            let start = after.resetsAt.addingTimeInterval(-ScheduleEngine.windowDuration)
            let inactive = PingConfirmation.noWindow(new, now: new.capturedAt)
            if inactive || (new.activeFiveHourWindow == true && start <= new.capturedAt && start >= old.capturedAt.addingTimeInterval(-tolerance)) {
                let replacement = inactive ? new.capturedAt : start
                if before.resetsAt.timeIntervalSince(replacement) > tolerance {
                    return MenuReset(date: new.capturedAt, early: true)
                }
                if before.resetsAt <= new.capturedAt { normal = before.resetsAt }
            }
        }
        return normal.map { MenuReset(date: $0, early: false) }
    }
}

extension MenuSummary {
    static func build(plan: NextAction?, usage: UsageSnapshot?, schedule: ScheduleEngine, tasks: [BlockedSession], confirmations: [ExecutionConfirmation] = [], observedReset: MenuReset? = nil, now: Date = Date(), requireFresh: Bool = true) -> MenuSummary {
        if plan?.note == "已停用" { return MenuSummary(headline: "已停用") }
        guard let plan else { return MenuSummary(headline: "正在同步", isSyncing: true) }
        guard plan.mode == .keepAlive || usage.map({ !requireFresh || $0.isFresh(at: now) }) == true else { return MenuSummary(headline: "正在同步", isSyncing: true) }
        let usage = usage.flatMap { !requireFresh || $0.sourceFile == "app-server" ? $0 : nil } ?? UsageSnapshot(fiveHour: nil, weekly: nil, capturedAt: .distantPast, sourceFile: "")
        let clock = DateFormatter(); clock.dateFormat = "HH:mm"
        let day = DateFormatter(); day.dateFormat = L10n.text("M月d日")
        func dayText(_ date: Date) -> String {
            if Calendar.current.isDate(date, inSameDayAs: now) { return L10n.text("今天") }
            if let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now), Calendar.current.isDate(date, inSameDayAs: yesterday) { return L10n.text("昨天") }
            if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now), Calendar.current.isDate(date, inSameDayAs: tomorrow) { return L10n.text("明天") }
            return day.string(from: date)
        }
        var result = MenuSummary(action: plan.mode.title)
        result.quotaAccountID = usage.accountID
        let weeklyExhausted = (usage.weekly?.usedPercent ?? 0) >= 100
        result.quotas = [("5小时", usage.fiveHour), ("1周", usage.weekly)].compactMap { name, window in
            guard let window else { return nil }
            let detail: String
            if name == "5小时", usage.activeFiveHourWindow == false { detail = "尚未开启窗口" }
            else if name == "5小时", usage.activeFiveHourWindow == nil { detail = "—" }
            else { detail = dayText(window.resetsAt) + " " + clock.string(from: window.resetsAt) }
            return MenuQuota(name: name, remaining: 100 - window.usedPercent, detail: detail,
                isBlockedByWeeklyLimit: name == "5小时" && weeklyExhausted)
        }
        let actionIsDue: Bool
        if case .ping = plan.decision { actionIsDue = true }
        else { actionIsDue = false }
        if let date = plan.date, date >= now || actionIsDue {
            result.headline = clock.string(from: date)
            result.statusDatePrefix = Calendar.current.isDate(date, inSameDayAs: now) ? "" : dayText(date)
            result.eyebrow = L10n.format("下一次 · %@", dayText(date))
            result.isTime = true
        } else {
            let syncing = plan.note.contains("同步") || plan.note.contains("确认")
            result.headline = syncing ? "正在同步" : plan.note == "当前无需保活" ? "无需保活" : plan.note == "请选择要继续的任务" ? "未选择会话" : plan.note
            result.isSyncing = syncing
            result.action = ""
        }
        if plan.mode == .resume || plan.needsRecoveryDecision {
            result.tasks = tasks.sorted { $0.blockedAt > $1.blockedAt }.prefix(1).map(\.displayName)
            result.taskCount = tasks.count
        }
        func confirmation(for start: Date) -> ExecutionConfirmation? {
            ExecutionConfirmation.windowOpening(at: start, accountID: usage.accountID, from: confirmations, asOf: now)
        }
        if let five = usage.fiveHour, usage.activeFiveHourWindow == true, five.resetsAt > now {
            let start = five.resetsAt.addingTimeInterval(-Double(five.windowMinutes) * 60)
            let windowOnPlan = schedule.keepAliveResetAt == five.resetsAt ? schedule.keepAliveWindowOnPlan :
                schedule.isWindowOnPlan(startingAt: start, confirmation: confirmation(for: start), history: confirmations)
            result.badge = windowOnPlan ? "计划内" : "计划外"
            let highlightsReset = plan.date == nil ? schedule.keepAliveResetAt == nil : !windowOnPlan
            if plan.mode != .resume, highlightsReset,
               usage.nextResetDate(at: requireFresh ? now : usage.capturedAt) == five.resetsAt {
                result.headline = clock.string(from: five.resetsAt)
                result.statusDatePrefix = Calendar.current.isDate(five.resetsAt, inSameDayAs: now) ? "" : dayText(five.resetsAt)
                result.eyebrow = L10n.format("当前额度 · %@", dayText(five.resetsAt))
                result.action = "额度重置"
                result.isTime = true
            }
        }
        if let actionDate = plan.date, actionDate >= now || actionIsDue {
            func point(_ date: Date, _ label: String, _ kind: MenuTimelinePoint.Kind, solid: Bool = false) -> MenuTimelinePoint {
                MenuTimelinePoint(date: date, time: clock.string(from: date),
                    day: Calendar.current.isDate(date, inSameDayAs: now) ? "" : dayText(date),
                    label: label, kind: kind, solidBefore: solid)
            }
            func completedPoint(_ date: Date, _ confirmation: ExecutionConfirmation) -> MenuTimelinePoint {
                if confirmation.kind == .resume {
                    return point(date, "已继续", .completedResume)
                }
                return point(date, "已保活", .completedKeepAlive)
            }
            func observedWindow(_ window: QuotaWindow) -> MenuTimelinePoint {
                let start = window.resetsAt.addingTimeInterval(-Double(window.windowMinutes) * 60)
                if let reset = observedReset, reset.date <= now, abs(start.timeIntervalSince(reset.date)) <= ScheduleEngine.alignmentTolerance {
                    return point(reset.date, reset.label, .reset)
                }
                return point(start, plan.mode == .keepAlive ? "窗口开始" : "开始", plan.mode == .keepAlive ? .keepAliveNotNeeded : .start)
            }
            var joinsCurrentWindow = false
            if let five = usage.fiveHour, usage.activeFiveHourWindow == true, five.resetsAt > now {
                let start = five.resetsAt.addingTimeInterval(-Double(five.windowMinutes) * 60)
                if start <= now {
                    // Only a confirmed operation matching this real window can claim completion.
                    let confirmed = confirmation(for: start)
                    if let confirmed { result.timeline.append(completedPoint(start, confirmed)) }
                    else { result.timeline.append(observedWindow(five)) }
                    if abs(actionDate.timeIntervalSince(five.resetsAt)) < ScheduleEngine.alignmentTolerance {
                        joinsCurrentWindow = true
                    } else if five.resetsAt < actionDate {
                        result.timeline.append(point(five.resetsAt, "重置", .reset, solid: true))
                    }
                }
            }
            result.timeline.append(point(actionDate, plan.mode == .resume ? "继续" : "保活",
                plan.mode == .resume ? .resume : .keepAlive, solid: joinsCurrentWindow))
            let historyStart = max(menuPlanCycleStart(schedule: schedule, now: now), Calendar.current.startOfDay(for: now))
            if let reset = observedReset, reset.date >= historyStart, reset.date <= now,
               !result.timeline.contains(where: { $0.date <= now && abs($0.date.timeIntervalSince(reset.date)) <= ScheduleEngine.alignmentTolerance }) {
                let index = result.timeline.firstIndex { $0.date > reset.date } ?? result.timeline.count
                result.timeline.insert(point(reset.date, reset.label, .reset), at: index)
            }
            if result.badge == "计划内", plan.mode == .keepAlive, result.timeline.count < 4 {
                let cycle = menuPlanCycleStart(schedule: schedule, now: actionDate)
                let opportunities = Set(schedule.keepAliveOpportunities(at: actionDate).map(\.date))
                for date in schedule.nodes(on: cycle) where date > actionDate && opportunities.contains(date) && result.timeline.count < 4 {
                    result.timeline.append(point(date, "计划", .scheduled))
                }
            }
            if let account = usage.accountID, !account.isEmpty, let first = result.timeline.first?.date {
                for fact in confirmations.sorted(by: { ($0.windowStart ?? $0.actionAt) > ($1.windowStart ?? $1.actionAt) }) where fact.accountID == account && !fact.existingWindow {
                    guard result.timeline.count < 4 else { break }
                    let date = fact.windowStart ?? fact.actionAt
                    guard fact.actionAt <= fact.confirmedAt, date <= fact.confirmedAt, fact.confirmedAt <= now,
                          date >= historyStart, date < first, !result.timeline.contains(where: {
                              $0.isHistory && fact.alignsWithWindowStarting(at: $0.date)
                          }) else { continue }
                    result.timeline.append(completedPoint(date, fact))
                }
                result.timeline.sort { $0.date < $1.date }
            }
        }
        return result
    }
}

/// Display continuity only. Cached summaries never supply quota or plans to the executor.
struct MenuPresentation {
    private struct Configuration: Equatable {
        let anchorMinutes: Int
        let autoResume: Bool
        let earlyRecoveryPolicy: String
        let choices: ResumeChoices
        let timeZone: String
    }
    private struct CachedSummary {
        let accountID: String?
        let plan: NextAction
        let tasks: [BlockedSession]
        let availableTasks: [BlockedSession]
        let choices: ResumeChoices
    }
    private var configuration: Configuration?
    private var lastVerifiedUsage: UsageSnapshot?
    private var observedReset: MenuReset?
    private var lastLiveUsage: UsageSnapshot?
    private var cached: CachedSummary?
    private var executionBase: (summary: MenuSummary, accountID: String?)?
    private var wasRunning = false
    private var wasRefreshing = false
    private var refreshRequested = false
    private var showsRefreshFeedback = false

    mutating func requestRefreshFeedback() {
        refreshRequested = true
        showsRefreshFeedback = true
    }

    mutating func build(plan: NextAction?, usage: UsageSnapshot?, schedule: ScheduleEngine,
                        tasks: [BlockedSession], availableTasks: [BlockedSession], choices: ResumeChoices,
                        enabled: Bool = true, keepAliveEnabled: Bool = true, autoResume: Bool = true, earlyRecoveryPolicy: String = "ask",
                        confirmations: [ExecutionConfirmation] = [], usageError: String? = nil,
                        usageErrorIsTransient: Bool = false, sessionError: String? = nil,
                        running: Bool = false, executionMode: NextActionMode? = nil,
                        executionFailure: String? = nil, executionFailureIsCurrent: Bool = false,
                        executionWarning: String? = nil, executionNotice: String? = nil, refreshing: Bool = false,
                        refreshMessage: String = "", displayUsage: UsageSnapshot? = nil, pushHealthy: Bool = false, accountContext: String? = nil, now: Date = Date()) -> MenuSummary {
        // Account context may be locally known while quota is temporarily unavailable.
        let usage = usage.flatMap { reading in accountContext.map({ $0 != reading.accountID }) == true ? nil : reading }
        // Notification delivery does not change the user's action plan.
        var currentChoices = choices
        currentChoices.readManualEvents = nil
        for key in currentChoices.recoveryDecisions?.keys.map({ $0 }) ?? [] {
            currentChoices.recoveryDecisions?[key]?.notification = .pending
        }
        var configuredChoices = currentChoices
        configuredChoices.recoveryDecisions = nil
        let currentConfiguration = Configuration(anchorMinutes: schedule.anchorMinutes, autoResume: autoResume,
            earlyRecoveryPolicy: earlyRecoveryPolicy, choices: configuredChoices,
            timeZone: TimeZone.current.identifier)
        let fatalIssue = (plan?.mode == .resume && sessionError != nil) || plan?.note == "账户已改变"
        let freshAccount = usage.flatMap { $0.sourceFile == "app-server" && $0.isFresh(at: now) ? $0.accountID : nil }
        let knownAccount = accountContext ?? freshAccount
        let previousAccount = lastLiveUsage?.accountID ?? cached?.accountID ?? executionBase?.accountID
        let changedAccount = knownAccount != nil && previousAccount != nil && knownAccount != previousAccount
        if changedAccount { lastLiveUsage = nil }
        if let usage, usage.sourceFile == "app-server", usage.accountID?.isEmpty == false, usage.capturedAt <= now.addingTimeInterval(5),
           lastLiveUsage == nil || (lastLiveUsage?.accountID == usage.accountID && usage.capturedAt >= lastLiveUsage!.capturedAt) {
            lastLiveUsage = usage
        }
        if !enabled || fatalIssue || changedAccount || configuration != currentConfiguration {
            cached = nil
            executionBase = nil
        }
        if changedAccount {
            observedReset = nil
            lastVerifiedUsage = nil
        }
        configuration = currentConfiguration
        let selected = tasks.sorted { $0.episodeKey < $1.episodeKey }
        let available = availableTasks.sorted { $0.episodeKey < $1.episodeKey }
        if let previous = cached, previous.choices != currentChoices {
            cached = nil
        }
        if refreshing && !wasRefreshing && !refreshRequested { showsRefreshFeedback = false }
        if pushHealthy && !refreshing && usageError == nil { showsRefreshFeedback = false }
        defer {
            wasRunning = running
            wasRefreshing = refreshing
            if !refreshing { refreshRequested = false }
            if !running { executionBase = nil }
        }

        if enabled, !fatalIssue, let usage, usage.isFresh(at: now), usage.accountID?.isEmpty == false,
           usage.capturedAt > (lastVerifiedUsage?.capturedAt ?? .distantPast) {
            if let previous = lastVerifiedUsage, let reset = MenuReset.confirmed(from: previous, to: usage) {
                if let existing = observedReset, abs(existing.date.timeIntervalSince(reset.date)) <= ScheduleEngine.alignmentTolerance {
                    observedReset = MenuReset(date: existing.date, early: existing.early || reset.early)
                } else { observedReset = reset }
            }
            lastVerifiedUsage = usage
        }
        var displayPlan = plan
        let hasFreshUsage = usage?.sourceFile == "app-server" && usage?.isFresh(at: now) == true
        if enabled, !fatalIssue, !hasFreshUsage, let previous = cached,
           plan?.mode == .resume, ["等待额度同步", "额度已过期，等待实时确认", "等待额度恢复确认", "正在同步窗口状态"].contains(plan?.note ?? ""),
           previous.tasks == selected, previous.availableTasks == available, previous.choices == currentChoices,
           previous.plan.date.map({ $0 >= now }) == true {
            displayPlan = previous.plan
        }
        let liveDisplayUsage = lastLiveUsage ?? UsageSnapshot(fiveHour: nil, weekly: nil, capturedAt: .distantPast,
            accountID: knownAccount, sourceFile: "app-server")
        var summary = enabled ? MenuSummary.build(plan: displayPlan, usage: plan?.note == "账户已改变" ? nil : liveDisplayUsage,
            schedule: schedule, tasks: tasks, confirmations: confirmations, observedReset: observedReset, now: now, requireFresh: false) : MenuSummary(headline: "已停用")
        var capturedAt = lastLiveUsage?.capturedAt
        if enabled, !fatalIssue, hasFreshUsage, let usage, let plan {
            cached = CachedSummary(accountID: usage.accountID,
                plan: plan, tasks: selected, availableTasks: available, choices: currentChoices)
        }
        if enabled, !fatalIssue, var displayUsage, displayUsage.sourceFile != "app-server",
           let authority = usage, authority.accountID == displayUsage.accountID,
           displayUsage.capturedAt > authority.capturedAt, displayUsage.capturedAt <= now,
           pushHealthy || now.timeIntervalSince(displayUsage.capturedAt) <= RolloutUsageReader.maximumAge, let plan {
            if summary.isSyncing, let date = plan.date, date >= now {
                summary = MenuSummary.build(plan: plan, usage: authority, schedule: schedule, tasks: tasks,
                    confirmations: confirmations, observedReset: observedReset, now: now, requireFresh: false)
            }
            // A single passive reading cannot verify a zero-use window on its own.
            if displayUsage.activeFiveHourWindow == nil, authority.sourceFile == "app-server",
               authority.accountID?.isEmpty == false, authority.activeFiveHourWindow == true,
               let five = authority.fiveHour, five == displayUsage.fiveHour, five.resetsAt > now {
                displayUsage.zeroUseWindowActive = true
            }
            let local = MenuSummary.build(plan: plan, usage: displayUsage, schedule: schedule, tasks: tasks, now: now, requireFresh: false)
            summary.quotas = local.quotas; summary.quotaAccountID = local.quotaAccountID
            capturedAt = displayUsage.capturedAt
        }
        if enabled, summary.tasks.isEmpty, !availableTasks.isEmpty {
            summary.tasks = availableTasks.sorted { $0.blockedAt > $1.blockedAt }.prefix(1).map(\.displayName)
            summary.taskCount = availableTasks.count
        }
        if enabled {
            if running && !wasRunning { executionBase = (summary, cached?.accountID ?? usage?.accountID) }
            summary.applyIssues(usageError: usageError, sessionError: sessionError, executionFailure: executionFailure,
                executionAction: executionMode == .resume ? "自动继续" : "保活", usageErrorIsTransient: usageErrorIsTransient,
                executionFailureIsCurrent: executionFailureIsCurrent)
            if !running, let executionNotice { summary.note = [summary.note, executionNotice].filter { !$0.isEmpty }.joined(separator: "\n") }
            if plan?.note == "账户已改变" {
                summary.headline = "账户已改变"
                summary.isSyncing = false
                summary.hasStatusIssue = true
            }
            if running {
                if executionMode != .resume, let previous = executionBase {
                    summary.timeline = previous.summary.timeline
                    summary.tasks = previous.summary.tasks
                    summary.taskCount = previous.summary.taskCount
                }
                summary.headline = executionMode == .resume ? "正在继续" : "正在保活"
                summary.action = ""; summary.isTime = false; summary.eyebrow = ""; summary.isSyncing = false
                if let executionWarning {
                    summary.warning = executionWarning
                    summary.note = executionWarning
                    summary.headline = "正在确认中"
                }
            } else {
                summary.applyUsageRefreshState(refreshing: refreshing, error: usageError)
            }
        }
        summary.applyRecoveryReminder(tasks: availableTasks, choices: choices, enabled: enabled, autoResume: autoResume)
        summary.isRefreshing = refreshing
        if !pushHealthy, let capturedAt {
            let clock = DateFormatter()
            clock.dateFormat = Calendar.current.isDate(capturedAt, inSameDayAs: now) ? "HH:mm:ss" : L10n.text("M月d日 HH:mm:ss")
            summary.refreshMessage = L10n.format("上次更新 · %@", clock.string(from: capturedAt))
        }
        if showsRefreshFeedback && !refreshMessage.isEmpty { summary.refreshMessage = refreshMessage }
        if !keepAliveEnabled { summary.timeline.removeAll { $0.date > now && [.keepAlive, .scheduled].contains($0.kind) } }
        return enabled ? summary : MenuSummary(headline: "已停用")
    }
}

extension MenuSummary {
    mutating func applyPingHistory(_ results: [PingNodeResult], accountID: String?, now: Date = Date()) {
        let calendar = Calendar.current
        let clock = DateFormatter(); clock.dateFormat = "HH:mm"
        for result in results.sorted(by: { $0.node > $1.node }) where result.accountID == accountID && calendar.isDate(result.node, inSameDayAs: now) && result.at <= now {
            let point = MenuTimelinePoint(date: result.node, time: clock.string(from: result.node), day: "", label: result.historyLabel,
                kind: .pingRecord, solidBefore: false, pingResult: result)
            let matches = timeline.indices.filter { index in
                let existing = timeline[index]
                guard existing.kind != .completedResume else { return false }
                return existing.pingResult?.node == result.node ||
                    (existing.kind == .completedKeepAlive && result.outcome == .newWindow &&
                        existing.date >= result.node && existing.date <= result.at) ||
                    (existing.kind == .completedKeepAlive && result.outcome == .windowActive && existing.date == result.node) ||
                    ([.start, .keepAliveNotNeeded].contains(existing.kind) &&
                        (existing.date == result.node || (result.outcome == .skipped &&
                            abs(existing.date.timeIntervalSince(result.node)) <= ScheduleEngine.alignmentTolerance))) ||
                    ([.scheduled, .keepAlive].contains(existing.kind) && existing.date == result.node && existing.date <= now)
            }
            if let first = matches.first {
                if result.outcome == .newWindow, timeline[first].kind == .completedKeepAlive {
                    let opened = timeline[first]
                    timeline[first] = MenuTimelinePoint(date: opened.date, time: opened.time, day: opened.day,
                        label: result.historyLabel, kind: .pingRecord, solidBefore: opened.solidBefore, pingResult: result)
                } else {
                    timeline[first] = point
                }
                for index in matches.dropFirst().reversed() { timeline.remove(at: index) }
            } else if timeline.count < 4 {
                timeline.append(point)
            } else if let preview = timeline.lastIndex(where: { $0.kind == .scheduled && $0.date > now }) {
                timeline[preview] = point
            } else if timeline.contains(where: { $0.kind == .keepAliveNotNeeded }),
                      let older = timeline.firstIndex(where: { $0.kind == .reset && $0.label == "已重置" && $0.date <= now }) {
                timeline[older] = point
            }
        }
        timeline.sort { $0.date < $1.date }
    }

    mutating func applyResumeTasks(operations: [ResumeOperation], pending: [BlockedSession], choices: ResumeChoices,
                                   enabled: Bool = true, autoResume: Bool = true) {
        let recordedKeys = Set(operations.map { $0.target.episodeKey })
        var counts: [String: Int] = [:]
        func waitingStatus(for task: BlockedSession) -> String {
            if !enabled { return "%d 个任务已暂停自动继续" }
            if !autoResume || choices.disabledEpisodes.contains(task.episodeKey) { return "%d 个任务已关闭自动继续" }
            return "%d 个任务等待自动继续"
        }
        for operation in operations {
            if operation.needsManualContinuation, !(choices.readManualEvents?.contains(operation.id) ?? false) {
                counts["%d 个任务需到 Codex 手动继续", default: 0] += 1
            } else if operation.respondedAt == nil {
                switch operation.phase {
                case .preparing, .sending, .confirming, .checking: counts["%d 个任务正在确认中", default: 0] += 1
                case .notSubmitted:
                    let waiting = waitingStatus(for: operation.target)
                    let key = operation.notSubmittedNeedsAttention ? "%d 个任务发送失败" :
                        waiting != "%d 个任务等待自动继续" ? waiting :
                        operation.waitsForAutomaticRetry ? waiting : "%d 个任务状态已更新"
                    counts[key, default: 0] += 1
                case .stopped: counts[operation.terminal == .quotaStopped ? waitingStatus(for: operation.target) : "%d 个任务续跑已停止", default: 0] += 1
                default: break
                }
            }
        }
        for target in pending where !recordedKeys.contains(target.episodeKey) {
            let choice = choices.recoveryDecisions?[target.episodeKey]
            let waiting = waitingStatus(for: target)
            let key = target.identityUncertain == true ? "%d 个任务正在确认中" : waiting != "%d 个任务等待自动继续" ? waiting :
                choice != nil && choice?.phase != .responded ? "%d 个任务待选择" : waiting
            counts[key, default: 0] += 1
        }
        let order = ["%d 个任务正在确认中", "%d 个任务发送失败", "%d 个任务续跑已停止", "%d 个任务需到 Codex 手动继续", "%d 个任务待选择", "%d 个任务等待自动继续", "%d 个任务状态已更新", "%d 个任务已暂停自动继续", "%d 个任务已关闭自动继续"]
        let labels = order.compactMap { key in counts[key].map { L10n.format(key, $0) } }
        tasks = labels.isEmpty ? [] : [labels.joined(separator: " · ")]
        taskCount = counts.values.reduce(0, +)
        tasksNeedAttention = ["%d 个任务发送失败", "%d 个任务续跑已停止", "%d 个任务需到 Codex 手动继续", "%d 个任务待选择"].contains { counts[$0] != nil }
        let confirmed = operations.filter { $0.respondedAt != nil }.count
        taskProgress = !operations.isEmpty && confirmed < operations.count ? L10n.format("已继续 %d/%d", confirmed, operations.count) : ""
        reminderTitle = ""; reminderBody = ""
        if enabled, counts["%d 个任务需到 Codex 手动继续"] != nil {
            headline = "需要手动继续"; action = ""; eyebrow = ""; isTime = false; isSyncing = false
            warning = L10n.text("需要手动继续")
        }
    }

    mutating func applyResumeHistory(_ operations: [ResumeOperation], accountID: String?, confirmations: [ExecutionConfirmation] = [], now: Date = Date()) {
        guard let accountID, !accountID.isEmpty else { return }
        let calendar = Calendar.current
        let visible = operations.filter { $0.accountID == accountID }
        let confirmed = visible.filter { operation in
            operation.respondedAt.map { operation.actionAt <= $0 && $0 <= now } == true
        }
        let confirmedIDs = Set(confirmed.map(\.id))
        let validConfirmations = confirmations.filter { $0.kind == .resume && $0.accountID == accountID &&
            $0.actionAt <= $0.confirmedAt && ($0.windowStart ?? $0.actionAt) <= $0.confirmedAt && $0.confirmedAt <= now
        }
        for index in timeline.indices where timeline[index].isHistory {
            let point = timeline[index]
            guard point.kind == .completedResume || point.kind == .resumeRecord else {
                timeline[index].operationIDs = []
                continue
            }
            let ids = point.operationIDs.union(validConfirmations.filter {
                $0.alignsWithWindowStarting(at: point.date)
            }.compactMap(\.operationID))
            let batches = Set(visible.filter { ids.contains($0.id) }.map(\.batchID))
            timeline[index].operationIDs = Set(visible.filter { ids.contains($0.id) || batches.contains($0.batchID) }.map(\.id))
        }
        let clock = DateFormatter(); clock.dateFormat = "HH:mm"
        let today = calendar.startOfDay(for: now)
        let represented = Set(timeline.flatMap(\.operationIDs))
        let missing = visible.filter { operation in
            !represented.contains(operation.id) && operation.actionAt >= today && operation.actionAt <= now && (confirmedIDs.contains(operation.id) ||
                (operation.receivedAt != nil && operation.endedAt != nil) || (operation.phase == .checking && !operation.protectsThread))
        }.sorted { $0.actionAt > $1.actionAt }
        for operation in missing {
            guard !timeline.contains(where: { $0.operationIDs.contains(operation.id) }) else { continue }
            if timeline.count == 4, confirmedIDs.contains(operation.id),
               let skipped = timeline.firstIndex(where: { $0.pingResult?.outcome == .skipped }) {
                timeline.remove(at: skipped)
            }
            guard timeline.count < 4 else { break }
            timeline.append(MenuTimelinePoint(date: operation.actionAt, time: clock.string(from: operation.actionAt),
                day: "",
                label: confirmedIDs.contains(operation.id) ? "已继续" : "续跑记录", kind: confirmedIDs.contains(operation.id) ? .completedResume : .resumeRecord,
                solidBefore: false, operationIDs: Set(visible.filter { $0.batchID == operation.batchID }.map(\.id))))
        }
        timeline.sort { $0.date < $1.date }
    }
}
