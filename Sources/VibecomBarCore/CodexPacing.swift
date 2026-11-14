import Foundation

// Codex weekly allowance is use-it-or-lose-it once a window starts: whatever
// is left at the reset is gone, while an account nobody has touched keeps its
// whole week (its window only starts on first use). Pacing turns that into
// two rules:
//
// 1. Work on the running window that resets soonest, so expiring allowance is
//    spent before allowance that would keep.
// 2. When the current pace would leave allowance unused at the reset, spend
//    the surplus on speed: Codex Fast mode draws included usage at 2.5x the
//    Standard rate for faster responses.

/// One reading of one account, kept to measure how fast the user works.
public struct CodexUsageSample: Codable, Equatable, Sendable {
    public let at: Date
    public let accountID: UUID
    public let usedFraction: Double
    /// Whether Vibecom had Fast mode on for new sessions when this was read.
    public let fast: Bool

    public init(at: Date, accountID: UUID, usedFraction: Double, fast: Bool) {
        self.at = at
        self.accountID = accountID
        self.usedFraction = usedFraction
        self.fast = fast
    }
}

/// Recent Codex readings across every saved account. Work moves between
/// accounts as they switch, so the pace is the user's, not one account's.
public struct CodexUsageHistory: Codable, Equatable, Sendable {
    public static let retention: TimeInterval = 48 * 3600
    public static let lookback: TimeInterval = 24 * 3600
    /// Less observation than this says too little about a pace to act on.
    public static let minimumCoverage: TimeInterval = 3 * 3600
    /// Readings closer together than this add noise, not information.
    static let minimumSpacing: TimeInterval = 4 * 60

    public private(set) var samples: [CodexUsageSample] = []

    public init(samples: [CodexUsageSample] = []) {
        self.samples = samples.sorted { $0.at < $1.at }
    }

    public mutating func record(_ statuses: [AccountStatus], fast: Bool, at now: Date) {
        for status in statuses where status.account.provider == .codex {
            guard let used = Self.weeklyUsage(status) else { continue }
            if let last = samples.last(where: { $0.accountID == status.id }),
                now.timeIntervalSince(last.at) < Self.minimumSpacing,
                last.usedFraction == used
            {
                continue
            }
            samples.append(
                CodexUsageSample(at: now, accountID: status.id, usedFraction: used, fast: fast))
        }
        samples.removeAll { now.timeIntervalSince($0.at) > Self.retention }
    }

    /// Weekly allowance used per hour at Standard speed, over the last day.
    /// Usage read while Fast mode was on is scaled back by its multiplier, so
    /// turning Fast on does not make the pace look faster and keep it on.
    /// Nil until there is enough history to say.
    public func standardRate(now: Date, fastMultiplier: Double = CodexPacer.fastMultiplier)
        -> Double?
    {
        let recent = samples.filter { now.timeIntervalSince($0.at) <= Self.lookback }
        guard let earliest = recent.first?.at, now.timeIntervalSince(earliest) >= Self.minimumCoverage
        else { return nil }
        var used = 0.0
        for accountSamples in Dictionary(grouping: recent, by: \.accountID).values {
            let ordered = accountSamples.sorted { $0.at < $1.at }
            for (before, after) in zip(ordered, ordered.dropFirst()) {
                let delta = after.usedFraction - before.usedFraction
                // A drop is a reset, not negative work.
                guard delta > 0 else { continue }
                used += after.fast ? delta / fastMultiplier : delta
            }
        }
        return used / (now.timeIntervalSince(earliest) / 3600)
    }

    static func weeklyUsage(_ status: AccountStatus) -> Double? {
        weeklyWindow(status)?.usedFraction
    }

    static func weeklyWindow(_ status: AccountStatus) -> UsageWindow? {
        guard let windows = status.snapshot?.windows, !windows.isEmpty else { return nil }
        return windows.first { $0.kind == .weekly } ?? windows.max { $0.usedFraction < $1.usedFraction }
    }
}

/// Whether new Codex sessions should run in Fast mode, and why.
public struct FastModePlan: Equatable, Sendable {
    public let fast: Bool
    public let explanation: String
    /// Where the active account lands at its reset at Standard speed.
    public let projectedStandard: Double?
}

public enum CodexPacer {
    /// Included-usage multiplier for Fast mode (OpenAI: 2.5x Standard).
    public static let fastMultiplier = 2.5
    /// Turn Fast on only when even Fast would finish at or below this.
    static let enterCeiling = 0.95
    /// Keep Fast on until Fast would run past this before the reset.
    static let stayCeiling = 1.05
    /// Close to spent, auto swap is about to take over.
    static let nearlySpent = 0.97
    /// Minimum lead for preferring another account's sooner reset.
    public static let rebalanceMargin: TimeInterval = 2 * 3600

    public static func plan(
        statuses: [AccountStatus], rate: Double?, currentlyFast: Bool, now: Date = Date()
    ) -> FastModePlan {
        let codex = statuses.filter { $0.account.provider == .codex }
        guard let active = codex.first(where: \.isActive) else {
            return FastModePlan(
                fast: false, explanation: "Pacing: no saved Codex account is signed in.",
                projectedStandard: nil)
        }
        let name = active.account.label
        guard let window = CodexUsageHistory.weeklyWindow(active), active.error == nil
            || active.error == .rateLimited || active.error == .unreachable
        else {
            return FastModePlan(
                fast: false, explanation: "Pacing: \(name) usage unknown, so Fast mode stays off.",
                projectedStandard: nil)
        }
        let used = window.usedFraction
        guard let resetsAt = window.resetsAt, resetsAt > now else {
            return FastModePlan(
                fast: false, explanation: "Pacing: \(name) has no upcoming reset, so Fast mode stays off.",
                projectedStandard: nil)
        }
        guard used > 0 else {
            return FastModePlan(
                fast: false,
                explanation: "Pacing: \(name)'s week hasn't started, so there is nothing to lose yet.",
                projectedStandard: nil)
        }
        guard used < nearlySpent else {
            return FastModePlan(
                fast: false,
                explanation: "Pacing: \(name) is at \(UsageFormatter.percent(used)); Fast mode off before the switch.",
                projectedStandard: used)
        }
        guard let rate else {
            return FastModePlan(
                fast: false,
                explanation: "Pacing: learning your pace (needs a few hours of readings).",
                projectedStandard: nil)
        }
        let hours = resetsAt.timeIntervalSince(now) / 3600
        let standard = used + rate * hours
        let fast = used + rate * fastMultiplier * hours
        let wantFast = fast <= (currentlyFast ? stayCeiling : enterCeiling)
        let landing = "at this pace \(name) reaches \(UsageFormatter.percent(min(standard, 1))) by its reset in \(UsageFormatter.hours(hours))"
        let explanation: String
        if wantFast {
            explanation = "Pacing: \(landing), so new sessions use Fast mode (about \(UsageFormatter.percent(min(fast, 1))) with Fast)."
        } else if standard < 1 {
            explanation = "Pacing: \(landing); Fast mode would run out early, so it stays off."
        } else {
            explanation = "Pacing: \(landing), so Standard speed already uses it all."
        }
        return FastModePlan(fast: wantFast, explanation: explanation, projectedStandard: standard)
    }
}

/// Moves new Codex sessions to the running window that resets soonest.
public enum CodexRebalancer {
    public static func decision(in statuses: [AccountStatus], now: Date = Date()) -> AutoSwapDecision? {
        let codex = statuses.filter { $0.account.provider == .codex }
        guard let active = codex.first(where: \.isActive), !AutoSwapPlanner.isNearLimit(active)
        else { return nil }
        let activeReset = runningReset(active, now: now)
        let candidates = codex.compactMap { status -> (AccountStatus, Date)? in
            guard !status.isActive, AutoSwapPlanner.isUsableDestination(status),
                !AutoSwapPlanner.isNearLimit(status), status.error == nil,
                let reset = runningReset(status, now: now)
            else { return nil }
            if let activeReset, reset > activeReset.addingTimeInterval(-CodexPacer.rebalanceMargin) {
                return nil
            }
            return (status, reset)
        }
        guard let best = candidates.min(by: { $0.1 < $1.1 }) else { return nil }
        return AutoSwapDecision(provider: .codex, from: active.account, to: best.0.account)
    }

    /// The reset of a window that has started. An untouched account's week
    /// only begins when it is used, so it has nothing to lose yet.
    static func runningReset(_ status: AccountStatus, now: Date) -> Date? {
        guard let window = CodexUsageHistory.weeklyWindow(status), window.usedFraction > 0,
            let reset = window.resetsAt, reset > now
        else { return nil }
        return reset
    }
}

/// Pacing's memory across launches: the readings behind the pace, and what
/// it changed in the Codex config so it can always put that back.
public struct CodexPacingState: Codable, Equatable, Sendable {
    public var history = CodexUsageHistory()
    public var speed = CodexSpeedState()

    public init() {}
}

public struct CodexPacingStore: Sendable {
    private let files: FileStore
    private let url: URL

    public init(files: FileStore, url: URL) {
        self.files = files
        self.url = url
    }

    public func load() -> CodexPacingState {
        guard let data = (try? files.read(url)) ?? nil else { return CodexPacingState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(CodexPacingState.self, from: data)) ?? CodexPacingState()
    }

    public func save(_ state: CodexPacingState) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try files.write(try encoder.encode(state), to: url)
    }
}
