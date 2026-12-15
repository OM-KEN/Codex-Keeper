import Foundation

enum NextActionMode {
    case keepAlive, resume
    var title: String { self == .resume ? "自动继续" : "保持活动" }
}

struct NextAction {
    var mode: NextActionMode
    var date: Date?
    var decision: KeeperDecision
    var note: String
    var needsRecoveryDecision = false
}

/// Choices refer to a quota-stop episode, so a later stop in the same task defaults to selected.
enum ResumeMessageMode: String, Codable {
    case localizedDefault = "default"
    case fixed, composerDraft
}

enum ResumeMessagePreferences {
    enum Mode: String { case localizedDefault = "default", custom }

    static let modeKey = "resumeMessageMode"
    static let customizedKey = "resumeMessageCustomized"

    static func mode(saved: String?, storedMode: String?, legacyCustomized: Bool) -> Mode {
        if let storedMode, let mode = Mode(rawValue: storedMode) { return mode }
        if let saved, !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           legacyCustomized || (saved != "继续" && saved != "Continue") { return .custom }
        return .localizedDefault
    }

    static func content(saved: String?, mode: Mode, localizedDefault: String) -> String {
        guard mode == .custom, let saved, !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return localizedDefault }
        return saved
    }

    static func current(defaults: UserDefaults = .standard) -> String {
        let saved = defaults.string(forKey: "resumeMessage")
        return content(saved: saved, mode: mode(saved: saved, storedMode: defaults.string(forKey: modeKey),
            legacyCustomized: defaults.bool(forKey: customizedKey)), localizedDefault: L10n.text("继续"))
    }
}

enum EarlyRecoveryPolicy: String, CaseIterable {
    case ask, immediately, keepPlan
    var title: String {
        switch self {
        case .ask: return L10n.text("询问我")
        case .immediately: return Bundle.main.localizedString(forKey: "earlyRecovery.automatic", value: "自动继续", table: "Localizable")
        case .keepPlan: return L10n.text("按计划继续")
        }
    }
}

struct RecoveryDecision: Codable, Equatable {
    enum NotificationState: String, Codable { case pending, requested, delivered, unavailable }
    enum Phase: String, Codable {
        case waitingForChoice, responded

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            switch value {
            case "waitingForActivity", "waitingForChoice": self = .waitingForChoice
            case "responded": self = .responded
            default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown recovery phase"))
            }
        }
    }
    let recoveredAt: Date
    var phase: Phase = .waitingForChoice
    var notification: NotificationState = .pending

    var message: String {
        switch phase {
        case .waitingForChoice:
            return L10n.text("额度提前恢复，可选择现在继续；确认正常恢复后会自动继续。")
        case .responded:
            return L10n.text("你已选择「现在继续」。若执行失败，请查看提示后重试。")
        }
    }
}

enum RecoveryChoice { case now, plan }

struct ResumeChoices: Codable, Equatable {
    var disabledEpisodes = Set<String>()
    var recoveryDecisions: [String: RecoveryDecision]?
    var readManualEvents: Set<String>?
    var messageModes: [String: ResumeMessageMode]?
    var messages: [String: String] = [:]

    mutating func requestRecoveryDecision(for task: BlockedSession, now: Date) {
        guard !disabledEpisodes.contains(task.episodeKey), recoveryDecisions?[task.episodeKey] == nil else { return }
        if recoveryDecisions == nil { recoveryDecisions = [:] }
        recoveryDecisions?[task.episodeKey] = RecoveryDecision(recoveredAt: now)
    }

    mutating func resolveRecoveryDecision(_ choice: RecoveryChoice, for task: BlockedSession) -> Bool {
        let key = task.episodeKey
        guard recoveryDecisions?[key]?.phase == .waitingForChoice, !disabledEpisodes.contains(key) else { return false }
        switch choice {
        case .now: recoveryDecisions?[key]?.phase = .responded
        case .plan: recoveryDecisions?.removeValue(forKey: key)
        }
        return true
    }

    func mode(for task: BlockedSession) -> ResumeMessageMode {
        if let mode = messageModes?[task.episodeKey] { return mode }
        return messages[task.episodeKey] == nil ? .localizedDefault : .fixed
    }
    func selected(_ tasks: [BlockedSession]) -> [BlockedSession] {
        tasks.filter { !disabledEpisodes.contains($0.episodeKey) }
    }
    mutating func disable(_ tasks: [BlockedSession]) {
        disabledEpisodes.formUnion(tasks.map(\.episodeKey))
    }
    func message(for task: BlockedSession, default value: String) -> String {
        guard mode(for: task) == .fixed else { return value }
        guard let custom = messages[task.episodeKey], !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return value }
        return custom
    }
}

extension ResumeChoices {
    private enum Legacy: CodingKey { case keepAliveEpisodes, deselectedEpisodes, ignoredEpisodes }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        disabledEpisodes = try values.decodeIfPresent(Set<String>.self, forKey: .disabledEpisodes) ?? []
        let legacy = try decoder.container(keyedBy: Legacy.self)
        for key in [Legacy.keepAliveEpisodes, .deselectedEpisodes, .ignoredEpisodes] {
            disabledEpisodes.formUnion(try legacy.decodeIfPresent(Set<String>.self, forKey: key) ?? [])
        }
        recoveryDecisions = try values.decodeIfPresent([String: RecoveryDecision].self, forKey: .recoveryDecisions)
        messageModes = try values.decodeIfPresent([String: ResumeMessageMode].self, forKey: .messageModes)
        messages = try values.decodeIfPresent([String: String].self, forKey: .messages) ?? [:]
        readManualEvents = try values.decodeIfPresent(Set<String>.self, forKey: .readManualEvents)
    }
}
