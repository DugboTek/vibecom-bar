import Foundation

/// A one-time reset an account has been granted: using it refills that
/// account's spent limits right away. Both providers hand these out (Claude
/// as "limit resets", Codex as "rate limit reset credits").
///
/// Claude: the weekly reset day does not move. A reset refills the limit
/// now, and the limit still resets on its usual day.
public struct LimitReset: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// Clears the weekly limits (Claude "full limit reset", Codex "Full reset").
        case full
        /// Gives back only what one model used this week (Claude's Fable reset).
        case model
        /// Clears the 5-hour session limit.
        case session
    }

    /// The grant (Claude) or credit (Codex) id. Empty when the provider only
    /// reported a count; Codex then picks the reset that expires first.
    public let id: String
    public let kind: Kind
    public let title: String
    /// How many of this grant are left.
    public let remaining: Int
    public let expiresAt: Date?
    /// False while the provider won't apply it yet, with `unavailableReason`.
    public let usableNow: Bool
    public let unavailableReason: String?

    public init(
        id: String, kind: Kind, title: String, remaining: Int, expiresAt: Date?,
        usableNow: Bool, unavailableReason: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.remaining = remaining
        self.expiresAt = expiresAt
        self.usableNow = usableNow
        self.unavailableReason = unavailableReason
    }

    /// A short name for prompts; `title` is the provider's own wording.
    public var shortName: String {
        switch kind {
        case .full: "full limit reset"
        case .model: "Fable reset"
        case .session: "5-hour reset"
        }
    }

    /// What the reset gives back, for a confirmation prompt.
    public func effect(for provider: Provider) -> String {
        switch (provider, kind) {
        case (.claude, .full):
            "Refills the weekly limit now. Its weekly reset day stays the same."
        case (.claude, .model):
            "Gives back what Fable used this week. The weekly reset day stays the same."
        case (_, .session):
            "Refills the 5-hour limit now. The weekly limit still applies."
        case (.codex, _):
            "Refills Codex's usage limits now."
        }
    }
}

/// What happened when a reset was used.
public enum LimitResetOutcome: Equatable, Sendable {
    case reset(remaining: Int?)
    /// Nothing to refill yet; the reset was not spent.
    case notLimited
    case alreadyUsed
    case noneLeft
    case cooldown(until: Date?)
    case unavailable(String)

    public var succeeded: Bool {
        if case .reset = self { return true }
        return false
    }

    public func message(for label: String) -> String {
        switch self {
        case .reset(let remaining):
            let left = remaining.map { " \($0) left of that kind." } ?? ""
            return "Reset \(label)'s limits.\(left)"
        case .notLimited:
            return "\(label) has nothing to reset yet, so the reset was kept."
        case .alreadyUsed:
            return "That reset on \(label) was already used."
        case .noneLeft:
            return "\(label) has no resets left."
        case .cooldown(let until):
            let when = until.map { " until \(UsageFormatter.resetDescription(at: $0, from: Date()))" } ?? ""
            return "\(label) can't use a reset\(when); it was kept."
        case .unavailable(let reason):
            return "\(label) couldn't use the reset (\(reason.replacingOccurrences(of: "_", with: " "))); it was kept."
        }
    }
}

// MARK: - Claude

/// Claude's limit resets ("cedar_ember" in Claude Code). The usage endpoint
/// lists them alongside the limits; one is spent with a POST to the
/// organization's `reset_rate_limits`.
public enum ClaudeLimitResets {
    public static let program = "cedar_ember"
    /// Claude Code reads usage with these parameters to get the reset grants.
    public static let usageQuery = "cedar_ember=1&skip_spend=1"

    static let grantID = try! NSRegularExpression(pattern: "^[a-z0-9_-]{1,40}$")

    /// The grants with resets left. Nil when the response says nothing about
    /// resets (the account was not offered any, or the surface was refused).
    public static func resets(from root: [String: Any]) -> [LimitReset]? {
        guard let block = root[program] as? [String: Any], block["eligible"] as? Bool == true
        else { return nil }
        let grants = block["grants"] as? [[String: Any]] ?? []
        return grants.compactMap(reset(from:))
    }

    static func reset(from grant: [String: Any]) -> LimitReset? {
        guard let id = grant["id"] as? String, isValidGrantID(id),
            let left = grant["resets_left"] as? Int, left > 0,
            grant["paused"] as? Bool != true
        else { return nil }
        // A grant that gives back what one model used is a model reset even
        // though its type reads "full"; "weekly" grants clear every weekly limit.
        let kind: LimitReset.Kind =
            grant["gives_back_weekly"] as? Bool == true ? .model
            : grant["type"] as? String == "session" ? .session : .full
        let label = (grant["label"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return LimitReset(
            id: id, kind: kind,
            title: label ?? (kind == .model ? "Fable reset" : "Limit reset"),
            remaining: left,
            expiresAt: (grant["ends_at"] as? String).flatMap(ISO8601.date(from:)),
            usableNow: grant["usable_now"] as? Bool ?? false,
            unavailableReason: grant["unavailable_reason"] as? String)
    }

    static func isValidGrantID(_ id: String) -> Bool {
        grantID.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil
    }

    public static func outcome(from data: Data) throws -> LimitResetOutcome {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.parse("reset response was not a JSON object")
        }
        let reason = root["reason"] as? String
        switch root["result"] as? String {
        case "reset": return .reset(remaining: root["resets_left"] as? Int)
        case "not_limited": return .notLimited
        case "already_used": return .alreadyUsed
        case "cooldown":
            return .cooldown(until: (root["cooldown_until"] as? String).flatMap(ISO8601.date(from:)))
        default: return .unavailable(reason ?? (root["result"] as? String) ?? "unknown")
        }
    }

    public static func claimRequest(
        accessToken: String, organizationUUID: String, grantID: String, requestID: String,
        userAgent: String
    ) -> URLRequest {
        let url = URL(string: "https://api.anthropic.com/api/organizations/\(organizationUUID)/reset_rate_limits")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["program": program, "grant_id": grantID, "request_id": requestID],
            options: [.sortedKeys])
        return request
    }
}

/// Anthropic only offers limit resets to Claude Code itself, so usage is read
/// the way Claude Code reads it: with the Claude Code login's own token and
/// Claude Code's client name and installed version.
public enum ClaudeCodeClient {
    public static let fallbackVersion = "2.1.325"

    public static var userAgent: String { "claude-cli/\(installedVersion()) (external, cli)" }

    /// The newest Claude Code installed by its native installer.
    public static func installedVersion(
        versionsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/claude/versions", isDirectory: true)
    ) -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: versionsDirectory.path)) ?? []
        return newest(names) ?? fallbackVersion
    }

    static func newest(_ names: [String]) -> String? {
        names
            .compactMap { name -> (String, [Int])? in
                let parts = name.split(separator: ".").map { Int($0) }
                guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return nil }
                return (name, parts.map { $0! })
            }
            .max { $0.1.lexicographicallyPrecedes($1.1) }?.0
    }
}

// MARK: - Codex

/// Codex's rate limit reset credits (`/wham/rate-limit-reset-credits`).
public enum CodexLimitResets {
    public static let listURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!
    public static let consumeURL = URL(
        string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume")!

    /// Available credits, the one that expires first first.
    public static func credits(from data: Data) throws -> [LimitReset] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.parse("reset credits response was not a JSON object")
        }
        let credits = (root["credits"] as? [[String: Any]] ?? []).compactMap { credit -> LimitReset? in
            guard let id = credit["id"] as? String, !id.isEmpty,
                credit["status"] as? String == "available",
                credit["is_supported_by_plan"] as? Bool != false
            else { return nil }
            return LimitReset(
                id: id, kind: .full, title: credit["title"] as? String ?? "Full reset",
                remaining: 1,
                expiresAt: (credit["expires_at"] as? String).flatMap(ISO8601.date(from:)),
                usableNow: true)
        }
        return credits.sorted { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
    }

    public static func outcome(from data: Data) throws -> LimitResetOutcome {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.parse("reset response was not a JSON object")
        }
        switch root["code"] as? String {
        case "reset": return .reset(remaining: nil)
        case "nothing_to_reset": return .notLimited
        case "no_credit": return .noneLeft
        case "already_redeemed": return .alreadyUsed
        case let code: return .unavailable(code ?? "unknown")
        }
    }

    /// The count Codex's usage reading carries, as one entry: using it spends
    /// the credit that expires first.
    public static func summary(_ credits: ResetCredits?) -> [LimitReset]? {
        guard let credits, credits.available > 0 else { return nil }
        return [LimitReset(
            id: "", kind: .full, title: "Full reset", remaining: credits.available,
            expiresAt: nil, usableNow: credits.usableNow > 0,
            unavailableReason: credits.usableNow > 0 ? nil : "needs_limit")]
    }
}
