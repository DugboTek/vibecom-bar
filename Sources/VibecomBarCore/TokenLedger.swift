import Foundation

/// Which coding tool a token event came from.
public enum CodingTool: String, Sendable, CaseIterable, Identifiable {
    case claudeCode
    case codex
    case gemini

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .gemini: "Gemini"
        }
    }
}

/// One billable request, derived from a transcript line. Only these counters and local grouping metadata
/// ever leave this file — prompts and responses are never kept.
public struct TokenEvent: Equatable, Sendable {
    public let folder: String?
    public let effort: String?
    public let tool: CodingTool
    public let model: String?
    public let usage: TokenUsage
    public let timestamp: Date
    /// List-price cost, or nil when the model has no published rate.
    public let cost: Double?

    public init(tool: CodingTool, model: String?, usage: TokenUsage, timestamp: Date,
                folder: String? = nil, effort: String? = nil) {
        self.folder = folder
        self.effort = effort?.lowercased()
        self.tool = tool
        self.model = model
        self.usage = usage
        self.timestamp = timestamp
        cost = Pricing.price(model: model, usage: usage)
    }
}

// MARK: - Parsing, ported from vibecom's cli/src/transcripts.ts

public enum ClaudeTranscript {
    static let usageMarker = Data(#""usage""#.utf8)

    /// A Claude Code transcript line with usage, keyed by the message it
    /// belongs to: a streamed reply repeats one message as it grows.
    public static func parse(_ line: Data) -> (key: String, event: TokenEvent)? {
        // Most lines are prompts, tool output and file contents; skip them unparsed.
        guard line.contains(marker: usageMarker),
            let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let message = record["message"] as? [String: Any],
            let usage = message["usage"] as? [String: Any],
            let timestamp = (record["timestamp"] as? String).flatMap(ISO8601.date(from:))
        else { return nil }

        let key =
            message["id"] as? String ?? record["requestId"] as? String ?? record["uuid"] as? String
        guard let key else { return nil }

        let creation = int(usage["cache_creation_input_tokens"])
        let oneHour = int((usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"])
        let tokens = TokenUsage(
            inputTokens: int(usage["input_tokens"]),
            outputTokens: int(usage["output_tokens"]),
            cacheReadTokens: int(usage["cache_read_input_tokens"]),
            cacheWrite5mTokens: max(0, creation - oneHour),
            cacheWrite1hTokens: oneHour)

        return (
            key,
            TokenEvent(
                tool: .claudeCode, model: message["model"] as? String, usage: tokens, timestamp: timestamp,
                folder: record["cwd"] as? String,
                effort: record["perTurnEffort"] as? String ?? record["effort"] as? String)
        )
    }
}

/// Pi writes one JSONL record per assistant response with aggregate token
/// counters. Read only metadata and counters from Gemini-backed Pi sessions.
public struct GeminiTranscript: Sendable {
    private var provider: String?
    private var model: String?
    private var folder: String?
    private var effort: String?

    public init() {}

    public mutating func consume(_ line: Data) -> (key: String, event: TokenEvent)? {
        guard line.contains(marker: Data(#""type""#.utf8)),
            let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return nil }
        let type = record["type"] as? String
        if type == "session" {
            folder = record["cwd"] as? String ?? folder
            return nil
        }
        if type == "model_change" {
            provider = record["provider"] as? String ?? provider
            model = record["modelId"] as? String ?? model
            return nil
        }
        if type == "thinking_level_change" {
            effort = record["thinkingLevel"] as? String ?? effort
            return nil
        }
        guard type == "message",
            let message = record["message"] as? [String: Any],
            message["role"] as? String == "assistant",
            let usage = message["usage"] as? [String: Any],
            let timestamp = (message["timestamp"] as? String ?? record["timestamp"] as? String)
                .flatMap(ISO8601.date(from:))
        else { return nil }

        let requestProvider = message["provider"] as? String ?? provider
        let requestModel = message["model"] as? String ?? model
        let isGemini = requestProvider?.localizedCaseInsensitiveContains("gemini") == true
            || requestProvider?.localizedCaseInsensitiveContains("google-ai-ultra") == true
            || requestModel?.localizedCaseInsensitiveContains("gemini") == true
        guard isGemini, let key = record["id"] as? String else { return nil }
        let requestEffort = message["providerThinkingLevel"] as? String
            ?? message["thinkingLevel"] as? String ?? effort
        let tokens = TokenUsage(
            inputTokens: int(usage["input"]),
            outputTokens: int(usage["output"]),
            cacheReadTokens: int(usage["cacheRead"]),
            cacheWrite5mTokens: int(usage["cacheWrite"]))
        return (key, TokenEvent(
            tool: .gemini, model: requestModel, usage: tokens, timestamp: timestamp,
            folder: folder, effort: requestEffort))
    }
}

/// Codex writes a running total after every event, so a request is a change
/// in that total; `last_token_usage` is the request itself.
public struct CodexTranscript: Sendable {
    private var previousTotal: [Int]?
    private var model: String?
    private var folder: String?
    private var effort: String?

    static let markers = [
        Data(#""token_count""#.utf8), Data(#""turn_context""#.utf8), Data(#""session_meta""#.utf8),
    ]

    public init() {}

    public mutating func consume(_ line: Data) -> TokenEvent? {
        guard Self.markers.contains(where: { line.contains(marker: $0) }),
            let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return nil }
        let payload = record["payload"] as? [String: Any] ?? [:]
        let type = record["type"] as? String

        if type == "session_meta" || type == "turn_context" {
            model = payload["model"] as? String ?? model
            folder = payload["cwd"] as? String ?? folder
            effort = payload["effort"] as? String ?? payload["reasoning_effort"] as? String
            return nil
        }
        guard payload["type"] as? String == "token_count",
            let info = payload["info"] as? [String: Any],
            let total = info["total_token_usage"] as? [String: Any]
        else { return nil }

        let tuple = [
            "input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens",
            "cache_write_input_tokens",
        ].map { int(total[$0]) }
        guard tuple != previousTotal else { return nil }
        previousTotal = tuple

        guard let last = info["last_token_usage"] as? [String: Any],
            let timestamp = (record["timestamp"] as? String).flatMap(ISO8601.date(from:))
        else { return nil }

        // Cached input is a subset of input, not a sibling of it.
        let wholeInput = int(last["input_tokens"])
        let cached = min(int(last["cached_input_tokens"]), wholeInput)
        return TokenEvent(
            tool: .codex,
            model: model,
            usage: TokenUsage(
                inputTokens: wholeInput - cached,
                outputTokens: int(last["output_tokens"]),
                cacheReadTokens: cached,
                cacheWrite5mTokens: int(last["cache_write_input_tokens"])),
            timestamp: timestamp, folder: folder, effort: effort)
    }
}

extension Data {
    /// memmem, which is far faster than `range(of:)` on multi-megabyte lines.
    func contains(marker: Data) -> Bool {
        withUnsafeBytes { haystack in
            marker.withUnsafeBytes { needle in
                memmem(haystack.baseAddress, haystack.count, needle.baseAddress, needle.count) != nil
            }
        }
    }
}

private func int(_ value: Any?) -> Int {
    (value as? Int) ?? (value as? Double).map { Int($0) } ?? 0
}

// MARK: - Totals

public struct TokenTotals: Equatable, Sendable {
    public var tokens = 0
    public var cost = 0.0
    public var unpricedTokens = 0

    public init() {}

    mutating func add(_ event: TokenEvent) {
        tokens += event.usage.total
        if let price = event.cost {
            cost += price
        } else {
            unpricedTokens += event.usage.total
        }
    }
}

public struct ModelTotals: Equatable, Sendable, Identifiable {
    public let model: String
    public let totals: TokenTotals
    public var id: String { model }
}

public struct TokenSummary: Equatable, Sendable {
    public var today = TokenTotals()
    public var week = TokenTotals()
    public var byTool: [CodingTool: TokenTotals] = [:]
    public var topModels: [ModelTotals] = []
    /// Today's tokens per local clock hour, 0...23.
    public var hourly: [Int] = Array(repeating: 0, count: 24)
    public var tokensPerMinute = 0
    public var lastActivity: Date?

    public init() {}

    public static let liveWindow: TimeInterval = 300

    /// Tokens are flowing right now.
    public func isLive(at now: Date) -> Bool {
        guard let lastActivity else { return false }
        return now.timeIntervalSince(lastActivity) < 120
    }
}

// MARK: - Ledger

/// Keeps a running count of the tokens Claude Code and Codex spend on this Mac,
/// read straight from the transcripts they write. Each update reads only what
/// was appended since the last one, so it can run every few seconds.
public actor TokenLedger {
    private struct FileState: Sendable {
        var offset: UInt64 = 0
        var size: UInt64 = 0
        var modified: Date = .distantPast
        var codex = CodexTranscript()
        var gemini = GeminiTranscript()
    }

    private let claudeRoot: URL
    private let codexRoot: URL
    private let geminiRoot: URL
    private let calendar: Calendar
    private let lookback: TimeInterval

    private var files: [String: FileState] = [:]
    /// Transcripts seen in the last full walk. Between walks only these are
    /// re-checked, which is a stat per file instead of walking thousands of folders.
    private var known: [String: CodingTool] = [:]
    private var lastWalk: Date?
    static let walkInterval: TimeInterval = 60
    /// Claude repeats a message while it streams and copies history into
    /// resumed sessions; keyed by message, the largest output wins.
    private var claudeMessages: [String: TokenEvent] = [:]
    private var codexEvents: [TokenEvent] = []
    private var geminiMessages: [String: TokenEvent] = [:]

    public init(
        claudeRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects"),
        codexRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions"),
        geminiRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/sessions"),
        calendar: Calendar = .current,
        lookback: TimeInterval = 8 * 86_400
    ) {
        self.claudeRoot = claudeRoot
        self.codexRoot = codexRoot
        self.geminiRoot = geminiRoot
        self.calendar = calendar
        self.lookback = lookback
    }

    private var reading = false

    public func update(now: Date = Date()) async -> TokenSummary {
        // Opening the popover can restart the feed during a background scan.
        // Never read the same offsets twice while the task group is suspended.
        guard !reading else { return summarize(now: now) }
        reading = true
        defer { reading = false }
        let trace = ProcessInfo.processInfo.environment["VIBECOM_LEDGER_TRACE"] != nil
        var mark = Date()
        func lap(_ label: String) {
            guard trace else { return }
            print("  ledger \(label): \(String(format: "%.3f", Date().timeIntervalSince(mark)))s")
            mark = Date()
        }
        let cutoff = now.addingTimeInterval(-lookback)
        var walked = false
        if lastWalk.map({ now.timeIntervalSince($0) >= Self.walkInterval || now < $0 }) ?? true {
            known = [:]
            walk(root: claudeRoot, tool: .claudeCode)
            walk(root: codexRoot, tool: .codex)
            walk(root: geminiRoot, tool: .gemini)
            lastWalk = now
            walked = true
        }
        let pending = known.compactMap { path, tool in changedFile(path: path, tool: tool, cutoff: cutoff) }
        lap("enumerate (\(pending.count) changed)")

        // Files are independent, so they are read on every core at once.
        let results = await withTaskGroup(of: FileRead.self) { group in
            for job in pending {
                group.addTask { Self.read(job) }
            }
            var collected: [FileRead] = []
            collected.reserveCapacity(pending.count)
            for await result in group { collected.append(result) }
            return collected
        }

        for result in results {
            for (key, event) in result.claude {
                if let existing = claudeMessages[key],
                    existing.usage.outputTokens > event.usage.outputTokens
                {
                    continue
                }
                claudeMessages[key] = event
            }
            codexEvents.append(contentsOf: result.codex)
            for (key, event) in result.gemini {
                geminiMessages[key] = event
            }
            files[result.job.path] = result.state
        }
        lap("read+merge (\(claudeMessages.count) claude, \(codexEvents.count) codex)")

        // Copying a week of events to drop the few that aged out cost more
        // than the rest of an update, so it happens once a walk, not every tick.
        if walked {
            prune(before: cutoff)
            forgetFiles(olderThan: cutoff)
        }
        lap("prune")
        let summary = summarize(now: now)
        lap("summarize")
        return summary
    }

    private struct ReadJob: Sendable {
        let path: String
        let tool: CodingTool
        let state: FileState
        let size: UInt64
        let modified: Date
    }

    private struct FileRead: Sendable {
        let job: ReadJob
        let state: FileState
        let claude: [(String, TokenEvent)]
        let codex: [TokenEvent]
        let gemini: [(String, TokenEvent)]
    }

    /// Walks with plain paths: Foundation's URL enumerator with resource values
    /// was forty times slower than `find` over the same tree.
    private func walk(root: URL, tool: CodingTool) {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return }
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".jsonl") else { continue }
            known[root.path + "/" + relative] = tool
        }
    }

    private func changedFile(path: String, tool: CodingTool, cutoff: Date) -> ReadJob? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let modifiedSeconds =
            Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        guard modifiedSeconds >= cutoff.timeIntervalSince1970 else { return nil }
        let modified = Date(timeIntervalSince1970: modifiedSeconds)
        let size = UInt64(info.st_size)

        var state = files[path] ?? FileState()
        guard size != state.size || modified != state.modified else { return nil }
        // Rewritten from scratch: start over rather than read garbage.
        if size < state.offset { state = FileState() }
        return ReadJob(path: path, tool: tool, state: state, size: size, modified: modified)
    }

    private static func read(_ job: ReadJob) -> FileRead {
        var state = job.state
        var claude: [(String, TokenEvent)] = []
        var codex: [TokenEvent] = []
        var gemini: [(String, TokenEvent)] = []
        defer {
            state.size = job.size
            state.modified = job.modified
        }

        guard
            let mapped = try? Data(
                contentsOf: URL(fileURLWithPath: job.path), options: [.alwaysMapped]),
            mapped.count > Int(state.offset)
        else {
            return FileRead(job: job, state: stamped(state, job), claude: [], codex: [], gemini: [])
        }

        let consumed: Int = mapped.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var cursor = Int(state.offset)
            let end = raw.count
            while cursor < end {
                // Only whole lines: the last one may still be mid-write.
                guard let newline = memchr(base + cursor, 0x0A, end - cursor) else { break }
                let lineEnd = base.distance(to: UnsafeRawPointer(newline))
                let length = lineEnd - cursor
                if length > 0 {
                    let line = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + cursor),
                                    count: length, deallocator: .none)
                    switch job.tool {
                    case .claudeCode:
                        if let parsed = ClaudeTranscript.parse(line) { claude.append(parsed) }
                    case .codex:
                        if let event = state.codex.consume(line) { codex.append(event) }
                    case .gemini:
                        if let parsed = state.gemini.consume(line) {
                            gemini.append(("\(job.path):\(parsed.key)", parsed.event))
                        }
                    }
                }
                cursor = lineEnd + 1
            }
            return cursor
        }
        state.offset = UInt64(consumed)
        return FileRead(
            job: job, state: stamped(state, job), claude: claude, codex: codex, gemini: gemini)
    }

    private static func stamped(_ state: FileState, _ job: ReadJob) -> FileState {
        var state = state
        state.size = job.size
        state.modified = job.modified
        return state
    }

    /// Read positions for transcripts that aged out of the window; the
    /// dictionary otherwise grows with every session ever started.
    private func forgetFiles(olderThan cutoff: Date) {
        files = files.filter { $0.value.modified >= cutoff }
    }

    private func prune(before cutoff: Date) {
        claudeMessages = claudeMessages.filter { $0.value.timestamp >= cutoff }
        codexEvents.removeAll { $0.timestamp < cutoff }
        geminiMessages = geminiMessages.filter { $0.value.timestamp >= cutoff }
    }

    public func insights(today: Bool, now: Date = Date()) -> UsageReport {
        let start = today ? calendar.startOfDay(for: now) : now.addingTimeInterval(-7 * 86400)
        var report = UsageReport()
        for event in claudeMessages.values where start...now ~= event.timestamp { report.add(event) }
        for event in codexEvents where start...now ~= event.timestamp { report.add(event) }
        for event in geminiMessages.values where start...now ~= event.timestamp { report.add(event) }
        return report
    }

    private func summarize(now: Date) -> TokenSummary {
        var summary = TokenSummary()
        let startOfDay = calendar.startOfDay(for: now)
        let weekStart = now.addingTimeInterval(-7 * 86_400)
        let liveStart = now.addingTimeInterval(-TokenSummary.liveWindow)
        var models: [String: TokenTotals] = [:]
        var liveTokens = 0

        func include(_ event: TokenEvent) {
            guard event.timestamp <= now else { return }
            if event.timestamp >= weekStart { summary.week.add(event) }
            if event.timestamp >= liveStart { liveTokens += event.usage.total }
            if summary.lastActivity.map({ event.timestamp > $0 }) ?? true {
                summary.lastActivity = event.timestamp
            }
            guard event.timestamp >= startOfDay else { return }

            summary.today.add(event)
            summary.byTool[event.tool, default: TokenTotals()].add(event)
            models[event.model ?? "unknown", default: TokenTotals()].add(event)
            let hour = calendar.component(.hour, from: event.timestamp)
            summary.hourly[hour] += event.usage.total
        }
        // Iterated in place: concatenating them copied every event each tick.
        for event in claudeMessages.values { include(event) }
        for event in codexEvents { include(event) }
        for event in geminiMessages.values { include(event) }

        summary.tokensPerMinute = liveTokens / Int(TokenSummary.liveWindow / 60)
        summary.topModels = models
            .filter { $0.value.tokens > 0 }
            .map { ModelTotals(model: $0.key, totals: $0.value) }
            .sorted { $0.totals.tokens > $1.totals.tokens }
        return summary
    }
}
