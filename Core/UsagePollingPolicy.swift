import Foundation

/// Polling cadence never grants permission to resume a user task.
struct UsagePollingPolicy: Equatable {
    static let activeInterval: TimeInterval = 20
    static let idleInterval: TimeInterval = 300
    static let preparation: TimeInterval = 120

    // A healthy push stream needs a boundary timer only.
    let interval: TimeInterval?
    let wakeAt: Date?

    static func evaluate(now: Date, schedule: ScheduleEngine, enabled: Bool, keepAliveEnabled: Bool = true,
                         scanned: Bool, scanError: String?, reliableUsage: Bool,
                         usage: UsageSnapshot?, runningTask: Bool, resumeDemand: Bool,
                         executing: Bool, criticalRefresh: Bool, recoveryDates: [Date] = [],
                         pushHealthy: Bool = false) -> UsagePollingPolicy {
        let fast = UsagePollingPolicy(interval: activeInterval, wakeAt: nil)
        guard reliableUsage, let usage, usage.accountID?.isEmpty == false,
              usage.capturedAt <= now.addingTimeInterval(5),
              usage.fiveHour != nil || usage.weekly != nil,
              usage.activeFiveHourWindow != nil, !criticalRefresh else { return fast }
        // Task activity and recovery demand are local facts, not reasons to poll the network.
        let lead = pushHealthy ? 0 : preparation
        if pushHealthy && recoveryDates.contains(where: { usage.capturedAt < $0 && $0 <= now }) { return fast }
        var boundaries = recoveryDates.filter { $0 > now }
        if enabled {
            var opportunities = keepAliveEnabled ? schedule.keepAliveOpportunities(at: now) : []
            if resumeDemand {
                opportunities += schedule.nominalKeepAliveOpportunities(at: now).map {
                    KeepAliveOpportunity(node: $0.node, date: $0.date, deadline: $0.node.addingTimeInterval(ScheduleEngine.alignmentTolerance))
                }
            }
            for opportunity in opportunities {
                if pushHealthy && usage.capturedAt >= opportunity.date { continue }
                if now >= opportunity.date.addingTimeInterval(-lead), now <= opportunity.deadline { return fast }
                boundaries.append(opportunity.date)
            }
        }
        for window in [usage.fiveHour, usage.weekly].compactMap({ $0 }) {
            if window.resetsAt <= now {
                if usage.capturedAt < window.resetsAt || window.usedPercent >= 100 { return fast }
            } else {
                boundaries.append(window.resetsAt)
            }
        }
        if boundaries.contains(where: { $0 > now && $0.timeIntervalSince(now) <= lead }) { return fast }
        let wake = boundaries.filter { $0 > now }.min()?.addingTimeInterval(-lead)
        return UsagePollingPolicy(interval: pushHealthy ? nil : idleInterval, wakeAt: wake)
    }


}

/// The provider uses the nominal round as the identity of a bounded retry opportunity.
struct UsageRetryOpportunity: Equatable {
    let node: Date
    let end: Date
}
