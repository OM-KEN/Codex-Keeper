import Foundation

/// Pure decisions; the execution coordinator rechecks the same enable switch before sending.
enum KeeperDecision: Equatable {
    case ping(reason: String)
    case resume(project: String, reason: String)
    case skip(reason: String)
    case wait(reason: String)

    var text: String {
        switch self {
        case .ping(reason: let r): return L10n.format("保活 · %@", L10n.text(r))
        case .resume(let p, let r): return L10n.format("续跑 %@ · %@", p, L10n.text(r))
        case .skip(reason: let r): return L10n.format("跳过 · %@", L10n.text(r))
        case .wait(reason: let r): return L10n.format("等待 · %@", L10n.text(r))
        }
    }
}

/// One plan supplies both the menu and the executor. Continuation requires fresh quota.
struct DecisionEngine {
    let schedule: ScheduleEngine

    func decide(now: Date = Date(), enabled: Bool, keepAliveEnabled: Bool = true, autoResume: Bool, earlyRecoveryPolicy: String,
                usage: UsageSnapshot?, blocked: [BlockedSession], observedRecovery: Bool = false) -> KeeperDecision {
        plan(now: now, enabled: enabled, keepAliveEnabled: keepAliveEnabled, autoResume: autoResume, earlyRecoveryPolicy: earlyRecoveryPolicy,
             usage: usage, blocked: blocked, observedRecovery: observedRecovery).decision
    }

    func plan(now: Date = Date(), calendar: Calendar = .current, enabled: Bool, keepAliveEnabled: Bool = true, autoResume: Bool,
              earlyRecoveryPolicy: String, usage: UsageSnapshot?, blocked: [BlockedSession],
              reservationUsage: UsageSnapshot? = nil, observedRecovery: Bool = false, heldForPlan: Bool = false, needsRecoveryDecision: Bool = false,
              reserveIdleDate: Bool = false) -> NextAction {
        let target = blocked.first
        let mode: NextActionMode = target != nil ? .resume : .keepAlive
        func wait(_ reason: String, at date: Date? = nil) -> NextAction {
            NextAction(mode: mode, date: date, decision: .wait(reason: reason), note: reason, needsRecoveryDecision: needsRecoveryDecision)
        }
        guard enabled else { return wait("已停用") }
        if target == nil {
            guard keepAliveEnabled else { return wait("保活已关闭") }
            return keepAlivePlan(now: now, calendar: calendar, usage: usage)
        }
        guard let usage, usage.fiveHour != nil || usage.weekly != nil else { return wait("等待额度同步") }
        guard usage.isFresh(at: now) else {
            if reserveIdleDate, let target, autoResume, !needsRecoveryDecision {
                let reserved = reservationUsage.flatMap { $0.accountID == usage.accountID && $0.capturedAt >= usage.capturedAt ? $0 : nil } ?? usage
                let exhausted = [reserved.fiveHour, reserved.weekly].compactMap { $0 }.filter { $0.usedPercent >= 100 }
                let reset = exhausted.map(\.resetsAt).max() ?? [target.fiveHourResetAt, target.weeklyResetAt].compactMap { $0 }.max()
                if let reset, reset > now {
                    let deferred = heldForPlan || (schedule.isInAnchorProtection(at: reset, calendar: calendar) && earlyRecoveryPolicy != "immediately")
                    return wait(deferred ? "恢复后顺延至计划时间" : "额度恢复并确认后续跑",
                        at: deferred ? schedule.firstNode(onOrAfter: reset, calendar: calendar) : reset)
                }
                return wait("额度已过期，等待实时确认", at: schedule.nextNode(after: now, calendar: calendar))
            }
            return wait("额度已过期，等待实时确认")
        }
        if target != nil && !autoResume { return wait("自动续跑已关闭") }
        let five = usage.fiveHour
        let exhausted = [five, usage.weekly].compactMap { $0 }.filter { $0.usedPercent >= 100 }
        let blockingReset = exhausted.map { $0.resetsAt }.max()
        let atNode = schedule.currentNode(at: now, calendar: calendar) != nil
        let nextNode = schedule.nextNode(after: now, calendar: calendar)
        if let target {
            if target.fiveHourResetAt != nil && five == nil || target.weeklyResetAt != nil && usage.weekly == nil {
                return wait("等待额度恢复确认")
            }
            if needsRecoveryDecision { return wait("等待续跑决定") }
            if let reset = blockingReset {
                guard reset > now else { return wait("等待额度恢复确认") }
                let date: Date
                if heldForPlan { date = schedule.firstNode(onOrAfter: reset, calendar: calendar) }
                else if schedule.isInAnchorProtection(at: reset, calendar: calendar), earlyRecoveryPolicy != "immediately" {
                    date = schedule.anchorProtection(at: reset, calendar: calendar).anchor
                } else { date = reset }
                return wait(date == reset ? "额度恢复并确认后续跑" : "恢复后顺延至计划时间", at: date)
            }
            guard usage.capturedAt > target.blockedAt else { return wait("等待额度恢复确认") }
            if earlyRecoveryPolicy == "ask", !observedRecovery, !heldForPlan,
               let reset = [target.fiveHourResetAt, target.weeklyResetAt].compactMap({ $0 }).max() {
                if reset > now {
                    let date = schedule.isInAnchorProtection(at: reset, calendar: calendar) ? schedule.anchorProtection(at: reset, calendar: calendar).anchor : reset
                    return wait(date == reset ? "额度恢复并确认后续跑" : "恢复后顺延至计划时间", at: date)
                }
                if usage.capturedAt < reset { return wait("等待额度恢复确认") }
            }
            if atNode { return NextAction(mode: .resume, date: now, decision: .resume(project: target.project, reason: "计划节点，额度已确认可用"), note: "额度已确认可用") }
            let inProtection = schedule.isInAnchorProtection(at: now, calendar: calendar)
            if observedRecovery && !inProtection && !heldForPlan {
                return NextAction(mode: .resume, date: now, decision: .resume(project: target.project, reason: "额度恢复已确认"), note: "额度恢复已确认")
            }
            switch heldForPlan ? "keepPlan" : earlyRecoveryPolicy {
            case "immediately":
                return NextAction(mode: .resume, date: now, decision: .resume(project: target.project, reason: "按选择立即继续"), note: "额度已恢复")
            default: return wait("按计划自动继续", at: nextNode)
            }
        }
        return wait("等待额度恢复确认")
    }

    private func keepAlivePlan(now: Date, calendar: Calendar, usage: UsageSnapshot?) -> NextAction {
        let opportunity = schedule.currentKeepAliveOpportunity(at: now, calendar: calendar)
        let next = schedule.nextKeepAliveNode(after: now, calendar: calendar)
        func wait(_ reason: String, at date: Date?) -> NextAction {
            NextAction(mode: .keepAlive, date: date, decision: .wait(reason: reason), note: reason)
        }
        if let usage, usage.isFresh(at: now) {
            let exhausted = [usage.fiveHour, usage.weekly].compactMap { $0 }.filter { $0.usedPercent >= 100 }
            if !exhausted.isEmpty {
                let reset = exhausted.map(\.resetsAt).max()!
                return wait("额度恢复后按计划保活", at: reset > now ? schedule.firstKeepAliveNode(onOrAfter: reset, calendar: calendar) : next)
            }
            if let five = usage.fiveHour, usage.activeFiveHourWindow == true, five.resetsAt > now {
                return NextAction(mode: .keepAlive, date: schedule.firstKeepAliveNode(onOrAfter: five.resetsAt, calendar: calendar),
                    decision: opportunity == nil ? .wait(reason: "等待下一可行计划节点") : .skip(reason: "已有有效 5 小时窗口"), note: "")
            }
        }
        if let opportunity {
            let knownInactive = usage?.isFresh(at: now) == true && usage?.fiveHour != nil && usage?.activeFiveHourWindow == false
            return NextAction(mode: .keepAlive, date: opportunity.date == opportunity.node ? now : opportunity.date,
                decision: .ping(reason: knownInactive ? "计划节点，当前无窗口" : "计划节点，尝试保活"), note: "")
        }
        return NextAction(mode: .keepAlive, date: next, decision: .wait(reason: "等待下一可行计划节点"), note: "")

    }
}

/// Distinguish an observed scheduled reset from an early/manual quota reset.
enum UsageRecovery {
    private static let observationTolerance: TimeInterval = 90
    static func hasAvailableQuota(for target: BlockedSession, usage: UsageSnapshot?, boundAccount: String?, now: Date) -> Bool {
        guard let account = boundAccount, !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let usage, usage.accountID == account, usage.isFresh(at: now), usage.capturedAt > target.blockedAt,
              usage.fiveHour != nil || usage.weekly != nil,
              (usage.fiveHour?.usedPercent ?? 0) < 100, (usage.weekly?.usedPercent ?? 0) < 100 else { return false }
        if target.fiveHourResetAt != nil && usage.fiveHour == nil { return false }
        if target.weeklyResetAt != nil && usage.weekly == nil { return false }
        return true
    }

    /// A task's confirmed future quota deadline supplies evidence independent of polling cadence.
    /// Only a new live same-account read can prove that this particular stop recovered early.
    static func isEarlyAfterQuotaStop(_ target: BlockedSession, from before: UsageSnapshot?, usage: UsageSnapshot?, boundAccount: String?, now: Date) -> Bool {
        guard target.identityUncertain != true,
              let before, before.sourceFile == "app-server", before.accountID == boundAccount,
              before.capturedAt > target.blockedAt, before.capturedAt <= (usage?.capturedAt ?? .distantPast),
              hasAvailableQuota(for: target, usage: usage, boundAccount: boundAccount, now: now),
              let reset = [before.fiveHour, before.weekly].compactMap({ $0 }).filter({ $0.usedPercent >= 100 }).map(\.resetsAt).max(),
              [target.fiveHourResetAt, target.weeklyResetAt].contains(reset),
              reset > target.blockedAt, reset.timeIntervalSince(now) > observationTolerance else { return false }
        return true
    }

    /// A known quota stop keeps its scheduled deadline through missed polls or environment invalidation.
    /// Historical evidence never replaces fresh quota or the executor's task/account checks.
    static func canResumeAfterScheduledReset(_ target: BlockedSession, usage: UsageSnapshot?, boundAccount: String?, now: Date) -> Bool {
        guard let account = boundAccount, !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let usage, usage.accountID == account, usage.isFresh(at: now),
              (usage.fiveHour?.usedPercent ?? 0) < 100, (usage.weekly?.usedPercent ?? 0) < 100,
              let reset = [target.fiveHourResetAt, target.weeklyResetAt].compactMap({ $0 }).max(),
              reset > target.blockedAt, reset <= now, usage.capturedAt >= reset else { return false }
        if target.fiveHourResetAt != nil && usage.fiveHour == nil { return false }
        if target.weeklyResetAt != nil && usage.weekly == nil { return false }
        return true
    }

    static func isNatural(from old: UsageSnapshot, to new: UsageSnapshot, now: Date) -> Bool {
        guard let account = old.accountID, !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, account == new.accountID,
              old.sourceFile == "app-server", new.isFresh(at: now),
              (old.fiveHour?.usedPercent ?? 0) >= 100 || (old.weekly?.usedPercent ?? 0) >= 100,
              (new.fiveHour?.usedPercent ?? 0) < 100, (new.weekly?.usedPercent ?? 0) < 100 else { return false }
        if (old.fiveHour?.usedPercent ?? 0) >= 100 && new.fiveHour == nil { return false }
        if (old.weekly?.usedPercent ?? 0) >= 100 && new.weekly == nil { return false }
        let exhausted = [old.fiveHour, old.weekly].compactMap { $0 }.filter { $0.usedPercent >= 100 }
        guard let reset = exhausted.map(\.resetsAt).max() else { return false }
        // The exhausted reading is historical evidence, not permission to send.
        // Bound each side of the expected reset independently; execution still requires fresh quota.
        return old.capturedAt < reset && reset.timeIntervalSince(old.capturedAt) <= observationTolerance &&
            new.capturedAt >= reset && new.capturedAt.timeIntervalSince(reset) <= observationTolerance
    }

    /// Missing samples or a small forecast drift do not prove an early reset.
    static func isEarly(from old: UsageSnapshot, to new: UsageSnapshot, now: Date) -> Bool {
        guard let account = old.accountID, !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, account == new.accountID,
              old.isFresh(at: new.capturedAt), new.isFresh(at: now), new.capturedAt >= old.capturedAt,
              (old.fiveHour?.usedPercent ?? 0) >= 100 || (old.weekly?.usedPercent ?? 0) >= 100,
              (new.fiveHour?.usedPercent ?? 0) < 100, (new.weekly?.usedPercent ?? 0) < 100 else { return false }
        if (old.fiveHour?.usedPercent ?? 0) >= 100 && new.fiveHour == nil { return false }
        if (old.weekly?.usedPercent ?? 0) >= 100 && new.weekly == nil { return false }
        let reset = [old.fiveHour, old.weekly].compactMap { $0 }.filter { $0.usedPercent >= 100 }.map(\.resetsAt).max()
        return reset.map { $0.timeIntervalSince(new.capturedAt) > observationTolerance } == true
    }
}
