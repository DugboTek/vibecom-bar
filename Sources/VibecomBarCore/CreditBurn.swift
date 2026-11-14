import Foundation

/// Codex keeps working after an account's weekly allowance runs out by
/// spending the account's purchased credits. A session started on that
/// account keeps its login, so switching accounts does not stop it. This finds
/// sessions doing that from the rate-limit readings Codex writes into each
/// session transcript after every turn.
public struct CreditBurn: Equatable, Sendable {
    /// The saved account the burning sessions belong to, when it could be told.
    public let accountID: UUID?
    public let accountLabel: String?
    public let sessions: Int
    /// Credits spent by those sessions in the lookback window.
    public let creditsSpent: Double
    public let sessionFiles: [URL]
}

public struct CreditBurnDetector: Sendable {
    /// A session counts as running when its transcript changed this recently.
    public static let activeWindow: TimeInterval = 15 * 60
    /// Credits spent within this period are reported.
    public static let lookback: TimeInterval = 60 * 60
    /// Only the end of each transcript is read; readings come after every turn.
    static let tailBytes = 512 * 1024

    private let sessionsDirectory: URL

    public init(sessionsDirectory: URL = CreditBurnDetector.defaultSessionsDirectory) {
        self.sessionsDirectory = sessionsDirectory
    }

    public static var defaultSessionsDirectory: URL {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        return home.appendingPathComponent("sessions", isDirectory: true)
    }

    struct Reading: Equatable {
        let at: Date
        let usedPercent: Double
        let balance: Double?
        let resetsAt: Date?
        let limitReached: Bool
    }

    public func burns(statuses: [AccountStatus], now: Date = Date()) -> [CreditBurn] {
        var byAccount: [UUID?: (sessions: Int, spent: Double, files: [URL])] = [:]
        for file in recentTranscripts(now: now) {
            let readings = Self.readings(in: tail(of: file))
            guard let spent = Self.creditsSpent(readings, now: now), spent > 0 else { continue }
            let account = Self.account(for: readings.last?.resetsAt, in: statuses)
            var entry = byAccount[account?.id] ?? (0, 0, [])
            entry.sessions += 1
            entry.spent += spent
            entry.files.append(file)
            byAccount[account?.id] = entry
        }
        return byAccount.map { id, entry in
            CreditBurn(
                accountID: id,
                accountLabel: statuses.first { $0.id == id }?.account.label,
                sessions: entry.sessions, creditsSpent: entry.spent, sessionFiles: entry.files)
        }
        .sorted { $0.creditsSpent > $1.creditsSpent }
    }

    /// Credits a transcript spent recently while its allowance was used up.
    static func creditsSpent(_ readings: [Reading], now: Date) -> Double? {
        guard let latest = readings.last, now.timeIntervalSince(latest.at) <= activeWindow,
            latest.usedPercent >= 100 || latest.limitReached
        else { return nil }
        let recent = readings.filter { now.timeIntervalSince($0.at) <= lookback && $0.balance != nil }
        var spent = 0.0
        for (before, after) in zip(recent, recent.dropFirst()) {
            guard let old = before.balance, let new = after.balance, new < old else { continue }
            // Credits only pay for usage past the allowance.
            guard after.usedPercent >= 100 || after.limitReached else { continue }
            spent += old - new
        }
        return spent
    }

    static func account(for resetsAt: Date?, in statuses: [AccountStatus]) -> AccountStatus? {
        guard let resetsAt else { return nil }
        return statuses
            .filter { $0.account.provider == .codex }
            .compactMap { status -> (AccountStatus, TimeInterval)? in
                guard let reset = CodexUsageHistory.weeklyWindow(status)?.resetsAt else { return nil }
                let gap = abs(reset.timeIntervalSince(resetsAt))
                return gap <= 600 ? (status, gap) : nil
            }
            .min { $0.1 < $1.1 }?.0
    }

    static func readings(in text: String) -> [Reading] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var result: [Reading] = []
        for line in text.split(separator: "\n") where line.contains("\"rate_limits\"") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                let stamp = object["timestamp"] as? String,
                let at = iso.date(from: stamp) ?? plain.date(from: stamp)
            else { continue }
            let payload = object["payload"] as? [String: Any]
            guard let limits = payload?["rate_limits"] as? [String: Any],
                let primary = limits["primary"] as? [String: Any],
                let used = primary["used_percent"] as? Double
            else { continue }
            let credits = limits["credits"] as? [String: Any]
            let balance = (credits?["balance"] as? String).flatMap(Double.init)
                ?? credits?["balance"] as? Double
            let resetsAt = (primary["resets_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
            result.append(
                Reading(
                    at: at, usedPercent: used, balance: balance, resetsAt: resetsAt,
                    limitReached: limits["rate_limit_reached_type"] is String))
        }
        return result.sorted { $0.at < $1.at }
    }

    private func recentTranscripts(now: Date) -> [URL] {
        let manager = FileManager.default
        let calendar = Calendar.current
        // Sessions are filed by start date; a long one may have started days ago.
        var folders: [URL] = []
        for daysAgo in 0..<8 {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            guard let year = parts.year, let month = parts.month, let date = parts.day else { continue }
            folders.append(
                sessionsDirectory
                    .appendingPathComponent(String(format: "%04d", year), isDirectory: true)
                    .appendingPathComponent(String(format: "%02d", month), isDirectory: true)
                    .appendingPathComponent(String(format: "%02d", date), isDirectory: true))
        }
        return folders.flatMap { folder -> [URL] in
            let files = (try? manager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return files.filter { url in
                guard url.pathExtension == "jsonl",
                    let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate
                else { return false }
                return now.timeIntervalSince(modified) <= Self.activeWindow
            }
        }
    }

    private func tail(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(Self.tailBytes) ? size - UInt64(Self.tailBytes) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // Drop a partial first line when reading from the middle.
        if start > 0, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return text
    }
}
