import Foundation

/// Using a limit reset automatically once every account of a provider is
/// spent, so work carries on (overnight, say) instead of waiting.
///
/// A reset refills an account now but leaves its weekly reset day where it
/// was, so the refill is worth most on the account whose weekly reset is
/// furthest away: it has the longest to be used before it would have come
/// back anyway. Only full limit resets are used, never a model (Fable) reset,
/// and only on accounts the user opted in.
public struct AutoResetDecision: Equatable, Sendable {
    public let account: StoredAccount
    public let reset: LimitReset
    public let weeklyResetsAt: Date?
}

public enum AutoResetPlanner {
    /// "Spent" for this purpose: a limit at 99.9% or over, or locked.
    public static let spentThreshold = 0.999
    /// A weekly reset closer than this is worth waiting for instead.
    public static let minimumWait: TimeInterval = 3600

    public static func isSpent(_ status: AccountStatus, claudeModel: String? = nil) -> Bool {
        AutoSwapPlanner.relevantWindows(status, claudeModel: claudeModel).contains {
            $0.isExhausted || $0.usedFraction >= spentThreshold
        }
    }

    /// At most one decision per provider.
    public static func decisions(
        in statuses: [AccountStatus], enabled: Set<UUID>, now: Date = Date(), claudeModel: String? = nil
    ) -> [AutoResetDecision] {
        guard !enabled.isEmpty else { return [] }
        return Provider.allCases.compactMap { provider in
            decision(for: provider, in: statuses, enabled: enabled, now: now, claudeModel: claudeModel)
        }
    }

    static func decision(
        for provider: Provider, in statuses: [AccountStatus], enabled: Set<UUID>, now: Date, claudeModel: String? = nil
    ) -> AutoResetDecision? {
        // Accounts that need signing in again can't be used either way.
        let usable = statuses.filter {
            $0.account.provider == provider && AutoSwapPlanner.isUsableDestination($0)
        }
        guard !usable.isEmpty, usable.allSatisfy({ isSpent($0, claudeModel: claudeModel) }) else { return nil }
        let candidates = usable.compactMap { status -> AutoResetDecision? in
            guard enabled.contains(status.id), let reset = fullReset(of: status) else { return nil }
            let weekly = weeklyReset(of: status, after: now)
            if let weekly, weekly.timeIntervalSince(now) < minimumWait { return nil }
            return AutoResetDecision(account: status.account, reset: reset, weeklyResetsAt: weekly)
        }
        return candidates.max { lhs, rhs in
            (lhs.weeklyResetsAt ?? .distantFuture) < (rhs.weeklyResetsAt ?? .distantFuture)
        }
    }

    /// The account's full reset that expires first.
    public static func fullReset(of status: AccountStatus) -> LimitReset? {
        (status.snapshot?.limitResets ?? [])
            .filter { $0.kind == .full && $0.remaining > 0 }
            .min { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
    }

    static func weeklyReset(of status: AccountStatus, after now: Date) -> Date? {
        let windows = AutoSwapPlanner.relevantWindows(status, claudeModel: nil)
        let weekly = windows.filter { $0.kind == .weekly || $0.kind == .weeklyModel }
        return (weekly.isEmpty ? windows : weekly)
            .compactMap(\.resetsAt).filter { $0 > now }.max()
    }

    /// One line for the activity log on accounts opted in, saying what will
    /// happen and when; nil when nothing is opted in.
    public static func explanation(
        in statuses: [AccountStatus], enabled: Set<UUID>, now: Date = Date()
    ) -> [String] {
        statuses.filter { enabled.contains($0.id) }.map { status in
            let name = "\(status.account.provider.displayName) \(status.account.label)"
            guard let reset = fullReset(of: status) else {
                return "Auto reset: \(name) has no full limit reset to use."
            }
            let expires = reset.expiresAt.map { ", use by \(UsageFormatter.resetDescription(at: $0, from: now))" } ?? ""
            return "Auto reset: armed on \(name) (\(reset.shortName)\(expires)); fires when every \(status.account.provider.displayName) account is at 99.9%."
        }
    }
}
