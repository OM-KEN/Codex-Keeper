import Foundation

/// 目标节奏计算（方案 §3/§4/§20）。
/// 用户只设「每日开始时间」，目标节点 = anchor / +5h / +10h / +15h。
/// 节点不是瞬间：reset 漂移几十秒仍属同一轮（宽限区，§4）。
/// 日锚点保护区 = 下一日锚点 - 5h 起（§20），防止新窗口跨过锚点。
struct ScheduleEngine {
    struct Anchor: Equatable {
        let minutes: Int
        let timeZoneID: String
    }

    /// 自动续跑保留节点后的三分钟宽限。
    static let alignmentTolerance: TimeInterval = 180
    /// 保活从实际开始节点起保留十分钟机会。
    static let keepAliveTolerance: TimeInterval = 600
    /// At most four consecutive rounds can accumulate delay before the daily anchor.
    static let keepAliveCycleDrift = 4 * keepAliveTolerance
    /// 5h 窗口时长
    static let windowDuration: TimeInterval = 5 * 3600

    /// 每日开始时间，分钟数（08:00 = 480）
    let anchorMinutes: Int
    var timeZoneID = Calendar.current.timeZone.identifier
    var anchor: Anchor { Anchor(minutes: anchorMinutes, timeZoneID: timeZoneID) }
    /// Official reset of the last verified same-account five-hour window.
    var keepAliveResetAt: Date? = nil
    /// A planned window can add an opportunity at its own reset.
    var keepAliveWindowOnPlan = true

    /// 当日四个目标节点（本地时间，可能跨到次日凌晨）
    func nodes(on day: Date = Date(), calendar: Calendar = .current) -> [Date] {
        let anchor = calendar.date(
            bySettingHour: anchorMinutes / 60,
            minute: anchorMinutes % 60,
            second: 0,
            of: day
        ) ?? day
        return (0..<4).map { anchor.addingTimeInterval(Double($0) * Self.windowDuration) }
    }

    /// 当前时刻之后的下一个节点（今日没有则取明日锚点）
    func nextNode(after now: Date = Date(), calendar: Calendar = .current) -> Date {
        let candidates = adjacentNodes(at: now, calendar: calendar)
        return candidates.first(where: { $0 > now }) ?? now
    }

    /// First schedule opportunity at or after a quota boundary, including later weeks.
    func firstNode(onOrAfter date: Date, calendar: Calendar = .current) -> Date {
        if currentNode(at: date, calendar: calendar) != nil { return date }
        return adjacentNodes(at: date, calendar: calendar).first { $0 >= date } ?? date
    }

    func firstKeepAliveNode(onOrAfter date: Date, calendar: Calendar = .current) -> Date {
        if currentKeepAliveNode(at: date, calendar: calendar) != nil { return date }
        return keepAliveOpportunities(at: date, calendar: calendar).map(\.date).first { $0 >= date } ?? date
    }

    func nextKeepAliveNode(after now: Date, calendar: Calendar = .current) -> Date {
        keepAliveOpportunities(at: now, calendar: calendar).map(\.date).first { $0 > now } ?? now
    }

    func keepAliveOpportunities(at now: Date, calendar: Calendar = .current) -> [KeepAliveOpportunity] {
        let nominal = nominalKeepAliveOpportunities(at: now, calendar: calendar)
        guard let reset = keepAliveResetAt else { return nominal }
        let start = reset.addingTimeInterval(-Self.windowDuration)
        guard now >= start else { return nominal }

        if !keepAliveWindowOnPlan {
            return nominal.filter { $0.deadline < start || $0.node >= reset }
        }

        // A known window replaces calendar opportunities that overlap it or its next attempt.
        let protection = anchorProtection(at: reset, calendar: calendar)
        let moved = nominal.first(where: {
            let drift = reset.timeIntervalSince($0.node)
            return drift >= -Self.alignmentTolerance && drift <= Self.keepAliveCycleDrift
        })
        let canKeepAlive = reset < protection.start && moved != nil
        let deadline = canKeepAlive ? min(reset.addingTimeInterval(Self.keepAliveTolerance), protection.start) : reset
        var opportunities = nominal.filter { $0.deadline < start || $0.node > deadline }
        if canKeepAlive, let moved {
            opportunities.removeAll { $0.node == moved.node }
            opportunities.append(KeepAliveOpportunity(node: moved.node, date: reset, deadline: deadline))
        }
        return opportunities.sorted { $0.date < $1.date }
    }

    func nominalKeepAliveOpportunities(at now: Date, calendar: Calendar = .current) -> [KeepAliveOpportunity] {
        adjacentNodes(at: now, calendar: calendar).map { node in
            KeepAliveOpportunity(node: node, date: node, deadline: node.addingTimeInterval(Self.keepAliveTolerance))
        }
    }

    func retryOpportunity(at now: Date, calendar: Calendar = .current) -> UsageRetryOpportunity? {
        currentKeepAliveOpportunity(at: now, calendar: calendar).map { UsageRetryOpportunity(node: $0.node, end: $0.deadline) }
    }

    private func adjacentNodes(at now: Date, calendar: Calendar) -> [Date] {
        (-1...1).flatMap { offset in
            nodes(on: calendar.date(byAdding: .day, value: offset, to: now) ?? now, calendar: calendar)
        }.sorted()
    }

    /// Grace is only after a node: never launch a request before the user's time.
    func currentNode(at now: Date = Date(), calendar: Calendar = .current) -> Date? {
        currentNode(at: now, calendar: calendar, tolerance: Self.alignmentTolerance)
    }

    func currentKeepAliveNode(at now: Date = Date(), calendar: Calendar = .current) -> Date? {
        currentKeepAliveOpportunity(at: now, calendar: calendar)?.node
    }

    func currentKeepAliveOpportunity(at now: Date, calendar: Calendar = .current) -> KeepAliveOpportunity? {
        guard !isInAnchorProtection(at: now, calendar: calendar) else { return nil }
        return keepAliveOpportunities(at: now, calendar: calendar).last {
            now >= $0.date && now <= $0.deadline
        }
    }

    func nominalKeepAliveNode(at now: Date, calendar: Calendar = .current) -> Date? {
        currentNode(at: now, calendar: calendar, tolerance: Self.keepAliveTolerance)
    }

    func isWindowOnPlan(startingAt start: Date, confirmation: ExecutionConfirmation?, history: [ExecutionConfirmation]) -> Bool {
        if nominalKeepAliveNode(at: start) != nil { return true }
        var candidate = confirmation
        while let opened = candidate {
            if let recordedAnchor = opened.keepAliveAnchor { return recordedAnchor == anchor }
            if nominalKeepAliveNode(at: opened.actionAt) != nil { return true }
            guard opened.keepAliveResetAt != nil else { return false }
            guard let node = opened.keepAliveNode else { return false }
            if nominalKeepAliveNode(at: node) != nil { return true }

            // Older confirmations can inherit a plan only from a matching earlier window.
            candidate = history.last {
                $0.accountID == opened.accountID && !$0.existingWindow && $0.actionAt <= $0.confirmedAt &&
                $0.confirmedAt < opened.actionAt &&
                $0.matchesKeepAliveWindow(reset: node)
            }
        }
        return false
    }

    private func currentNode(at now: Date, calendar: Calendar, tolerance: TimeInterval) -> Date? {
        adjacentNodes(at: now, calendar: calendar).last {
            now >= $0 && now.timeIntervalSince($0) <= tolerance
        }
    }

    /// 日锚点保护区：从「下一日锚点 - 5h」到锚点
    func anchorProtection(at now: Date = Date(), calendar: Calendar = .current) -> (start: Date, anchor: Date) {
        let todayAnchor = nodes(on: now, calendar: calendar)[0]
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        let anchor = now < todayAnchor ? todayAnchor : nodes(on: tomorrow, calendar: calendar)[0]
        return (anchor.addingTimeInterval(-Self.windowDuration), anchor)
    }

    func isInAnchorProtection(at now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let (start, anchor) = anchorProtection(at: now, calendar: calendar)
        return now >= start && now < anchor
    }
}

struct KeepAliveOpportunity: Equatable {
    /// The nominal round remains the same if its official reset moves.
    let node: Date
    let date: Date
    let deadline: Date
}
