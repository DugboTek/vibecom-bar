import Foundation
import Testing

@testable import VibecomBarCore

private let now = Date(timeIntervalSince1970: 1_794_000_000)
private let hour: TimeInterval = 3600

private func codex(
    _ label: String, active: Bool = false, used: Double, resetIn: TimeInterval?,
    error: AccountError? = nil, id: UUID = UUID()
) -> AccountStatus {
    AccountStatus(
        account: StoredAccount(
            id: id, provider: .codex, label: label, identity: AccountIdentity(email: label)),
        snapshot: UsageSnapshot(
            provider: .codex,
            windows: [
                UsageWindow(
                    id: "primary", label: "Weekly", kind: .weekly, usedFraction: used,
                    resetsAt: resetIn.map { now.addingTimeInterval($0) })
            ],
            plan: "pro", email: label, accountID: nil, fetchedAt: now),
        error: error, isActive: active)
}

@Suite("Codex pace history")
struct CodexUsageHistoryTests {
    @Test("measures allowance used per hour across every account")
    func rateAcrossAccounts() throws {
        let a = UUID(), b = UUID()
        let history = CodexUsageHistory(samples: [
            CodexUsageSample(at: now - 10 * hour, accountID: a, usedFraction: 0.10, fast: false),
            CodexUsageSample(at: now - 5 * hour, accountID: a, usedFraction: 0.30, fast: false),
            CodexUsageSample(at: now - 5 * hour, accountID: b, usedFraction: 0.00, fast: false),
            CodexUsageSample(at: now, accountID: b, usedFraction: 0.30, fast: false),
        ])
        let rate = try #require(history.standardRate(now: now))
        #expect(abs(rate - 0.05) < 0.0001)  // 50% over 10 hours
    }

    @Test("scales usage read during Fast mode back to Standard speed")
    func fastUsageIsScaled() throws {
        let a = UUID()
        let history = CodexUsageHistory(samples: [
            CodexUsageSample(at: now - 4 * hour, accountID: a, usedFraction: 0.0, fast: true),
            CodexUsageSample(at: now, accountID: a, usedFraction: 0.5, fast: true),
        ])
        let rate = try #require(history.standardRate(now: now))
        #expect(abs(rate - 0.05) < 0.0001)  // 0.5 / 2.5 over 4 hours
    }

    @Test("treats a drop as a reset, not negative work")
    func resetIsNotNegative() throws {
        let a = UUID()
        let history = CodexUsageHistory(samples: [
            CodexUsageSample(at: now - 6 * hour, accountID: a, usedFraction: 0.9, fast: false),
            CodexUsageSample(at: now - 3 * hour, accountID: a, usedFraction: 0.0, fast: false),
            CodexUsageSample(at: now, accountID: a, usedFraction: 0.3, fast: false),
        ])
        let rate = try #require(history.standardRate(now: now))
        #expect(abs(rate - 0.05) < 0.0001)
    }

    @Test("waits for a few hours of readings before naming a pace")
    func needsCoverage() {
        let a = UUID()
        let history = CodexUsageHistory(samples: [
            CodexUsageSample(at: now - hour, accountID: a, usedFraction: 0.1, fast: false),
            CodexUsageSample(at: now, accountID: a, usedFraction: 0.2, fast: false),
        ])
        #expect(history.standardRate(now: now) == nil)
    }

    @Test("records Codex accounts only, skips repeats, and forgets old readings")
    func recordingRules() {
        let id = UUID()
        var history = CodexUsageHistory(samples: [
            CodexUsageSample(at: now - 50 * hour, accountID: id, usedFraction: 0.1, fast: false)
        ])
        let claude = AccountStatus(
            account: StoredAccount(provider: .claude, label: "c", identity: AccountIdentity()),
            snapshot: UsageSnapshot(
                provider: .claude,
                windows: [UsageWindow(id: "w", label: "W", kind: .weekly, usedFraction: 0.5, resetsAt: nil)],
                plan: nil, email: nil, accountID: nil, fetchedAt: now))
        let status = codex("a", used: 0.2, resetIn: 10 * hour, id: id)
        history.record([status, claude], fast: true, at: now)
        history.record([status], fast: true, at: now + 60)
        #expect(history.samples.count == 1)
        #expect(history.samples.first?.usedFraction == 0.2)
        #expect(history.samples.first?.fast == true)
    }
}

@Suite("Codex pacing")
struct CodexPacerTests {
    @Test("turns Fast mode on when even Fast leaves allowance at the reset")
    func surplusTurnsFastOn() {
        // 17% used, 42h left, 0.85%/h: Standard lands ~53%, Fast ~106%... too much.
        // At 0.8%/h Fast lands 0.17 + 0.008 * 2.5 * 40 = 0.97 > 0.95, stays off;
        // at 0.7%/h it is 0.87, so it turns on.
        let statuses = [codex("sd", active: true, used: 0.17, resetIn: 40 * hour)]
        let off = CodexPacer.plan(statuses: statuses, rate: 0.008, currentlyFast: false, now: now)
        #expect(!off.fast)
        let on = CodexPacer.plan(statuses: statuses, rate: 0.007, currentlyFast: false, now: now)
        #expect(on.fast)
        #expect(on.explanation.contains("Fast mode"))
    }

    @Test("keeps Fast mode on a little past the turn-on line so it does not flicker")
    func hysteresis() {
        let statuses = [codex("sd", active: true, used: 0.17, resetIn: 40 * hour)]
        // Fast would land at 0.97: above the 0.95 entry line, below the 1.05 exit line.
        #expect(!CodexPacer.plan(statuses: statuses, rate: 0.008, currentlyFast: false, now: now).fast)
        #expect(CodexPacer.plan(statuses: statuses, rate: 0.008, currentlyFast: true, now: now).fast)
        // 0.17 + 0.0095 * 2.5 * 40 = 1.12: past the exit line.
        #expect(!CodexPacer.plan(statuses: statuses, rate: 0.0095, currentlyFast: true, now: now).fast)
    }

    @Test("leaves Fast mode off while there is no pace yet")
    func learningPace() {
        let plan = CodexPacer.plan(
            statuses: [codex("sd", active: true, used: 0.3, resetIn: 40 * hour)],
            rate: nil, currentlyFast: true, now: now)
        #expect(!plan.fast)
        #expect(plan.explanation.contains("learning"))
    }

    @Test("does not speed up an account whose week has not started")
    func untouchedAccount() {
        let plan = CodexPacer.plan(
            statuses: [codex("dev", active: true, used: 0, resetIn: 168 * hour)],
            rate: 0.001, currentlyFast: false, now: now)
        #expect(!plan.fast)
    }

    @Test("turns Fast mode off as the account nears its limit")
    func nearlySpent() {
        let plan = CodexPacer.plan(
            statuses: [codex("sd", active: true, used: 0.98, resetIn: 40 * hour)],
            rate: 0.0001, currentlyFast: true, now: now)
        #expect(!plan.fast)
    }

    @Test("stays off when usage cannot be read")
    func unreadable() {
        let plan = CodexPacer.plan(
            statuses: [codex("sd", active: true, used: 0.2, resetIn: 40 * hour, error: .needsLogin)],
            rate: 0.001, currentlyFast: true, now: now)
        #expect(!plan.fast)
    }
}

@Suite("Codex rebalancing")
struct CodexRebalancerTests {
    @Test("moves new sessions to a running window that resets sooner")
    func prefersSoonerRunningWindow() throws {
        let statuses = [
            codex("sd", active: true, used: 0.17, resetIn: 42 * hour),
            codex("gmail", used: 0.4, resetIn: 20 * hour),
            codex("dev", used: 0, resetIn: 168 * hour),
        ]
        let decision = try #require(CodexRebalancer.decision(in: statuses, now: now))
        #expect(decision.to.label == "gmail")
    }

    @Test("leaves untouched accounts alone: their week has not started")
    func ignoresUntouched() {
        let statuses = [
            codex("sd", active: true, used: 0.17, resetIn: 42 * hour),
            codex("dev", used: 0, resetIn: 1 * hour),
        ]
        #expect(CodexRebalancer.decision(in: statuses, now: now) == nil)
    }

    @Test("needs a meaningful lead before switching")
    func margin() {
        let statuses = [
            codex("sd", active: true, used: 0.17, resetIn: 42 * hour),
            codex("gmail", used: 0.4, resetIn: 41 * hour),
        ]
        #expect(CodexRebalancer.decision(in: statuses, now: now) == nil)
    }

    @Test("skips accounts that are spent or need signing in")
    func skipsUnusable() {
        let statuses = [
            codex("sd", active: true, used: 0.17, resetIn: 42 * hour),
            codex("gmail", used: 1, resetIn: 5 * hour),
            codex("other", used: 0.3, resetIn: 6 * hour, error: .needsLogin),
        ]
        #expect(CodexRebalancer.decision(in: statuses, now: now) == nil)
    }

    @Test("starts on a running window instead of opening an untouched week")
    func leavesUntouchedActive() throws {
        let statuses = [
            codex("dev", active: true, used: 0, resetIn: 168 * hour),
            codex("sd", used: 0.5, resetIn: 30 * hour),
        ]
        let decision = try #require(CodexRebalancer.decision(in: statuses, now: now))
        #expect(decision.to.label == "sd")
    }

    @Test("leaves a nearly spent active account to auto swap")
    func nearLimitIsAutoSwaps() {
        let statuses = [
            codex("sd", active: true, used: 0.995, resetIn: 42 * hour),
            codex("gmail", used: 0.4, resetIn: 20 * hour),
        ]
        #expect(CodexRebalancer.decision(in: statuses, now: now) == nil)
    }
}

@Suite("Codex config edits")
struct CodexConfigTextTests {
    static let sample = """
        # my config
        model = "gpt-6.1-sol"
        service_tier = "default"

        [projects."/Users/me/app"]
        trust_level = "trusted"

        """

    @Test("reads the two Fast mode keys")
    func readsValues() {
        let values = CodexConfigText.values(in: Self.sample + "\n[features]\nfast_mode = false # off\n")
        #expect(values.serviceTier == "\"default\"")
        #expect(values.fastModeFeature == "false")
    }

    @Test("replaces service_tier in place and adds a features table, leaving the rest alone")
    func setsFast() {
        let updated = CodexConfigText.setting(
            .init(serviceTier: "\"fast\"", fastModeFeature: "true"), in: Self.sample)
        #expect(updated.contains("service_tier = \"fast\"\n\n[projects"))
        #expect(updated.contains("# my config\nmodel = \"gpt-6.1-sol\""))
        #expect(updated.hasSuffix("trust_level = \"trusted\"\n\n[features]\nfast_mode = true\n"))
        #expect(CodexConfigText.values(in: updated).fastModeFeature == "true")
    }

    @Test("adds a missing top-level key above the first table")
    func insertsTopLevel() {
        let text = "model = \"x\"\n\n[features]\nother = 1\n"
        let updated = CodexConfigText.setting(
            .init(serviceTier: "\"fast\"", fastModeFeature: "true"), in: text)
        #expect(updated == "model = \"x\"\nservice_tier = \"fast\"\n\n[features]\nother = 1\nfast_mode = true\n")
    }

    @Test("updates a dotted features.fast_mode key where it already is")
    func dottedKey() {
        let text = "features.fast_mode = false\nservice_tier = \"flex\"\n"
        let updated = CodexConfigText.setting(
            .init(serviceTier: "\"fast\"", fastModeFeature: "true"), in: text)
        #expect(updated == "features.fast_mode = true\nservice_tier = \"fast\"\n")
    }

    @Test("removes keys whose original value was absent")
    func removesKeys() {
        let text = "service_tier = \"fast\"\n\n[features]\nfast_mode = true\nother = 1\n"
        let updated = CodexConfigText.setting(.init(serviceTier: nil, fastModeFeature: nil), in: text)
        #expect(updated == "\n[features]\nother = 1\n")
        let onlyKey = "model = \"x\"\nservice_tier = \"fast\"\n\n[features]\nfast_mode = true\n"
        let cleaned = CodexConfigText.setting(.init(serviceTier: nil, fastModeFeature: nil), in: onlyKey)
        #expect(cleaned == "model = \"x\"\n")
    }
}

@Suite("Codex Fast mode switch")
struct CodexSpeedControllerTests {
    let url = URL(fileURLWithPath: "/home/.codex/config.toml")

    @Test("turns Fast on, then puts the file back exactly as it was")
    func roundTrip() throws {
        let files = MemoryFileStore([url.path: Data(CodexConfigTextTests.sample.utf8)])
        let controller = CodexSpeedController(files: files, configURL: url)
        var state = CodexSpeedState()

        #expect(try controller.apply(fast: true, state: &state) == .enabledFast)
        #expect(state.managing)
        let fast = String(decoding: try #require(files.contents(at: url.path)), as: UTF8.self)
        #expect(CodexConfigText.values(in: fast).serviceTier == "\"fast\"")
        #expect(try controller.apply(fast: true, state: &state) == .unchanged)

        #expect(try controller.apply(fast: false, state: &state) == .restored)
        #expect(!state.managing)
        let restored = String(decoding: try #require(files.contents(at: url.path)), as: UTF8.self)
        #expect(restored == CodexConfigTextTests.sample)
    }

    @Test("steps back when the user changes service_tier themselves")
    func userTakesOver() throws {
        let files = MemoryFileStore([url.path: Data(CodexConfigTextTests.sample.utf8)])
        let controller = CodexSpeedController(files: files, configURL: url)
        var state = CodexSpeedState()
        _ = try controller.apply(fast: true, state: &state)
        let edited = CodexConfigText.setting(
            .init(serviceTier: "\"flex\"", fastModeFeature: "true"),
            in: String(decoding: try #require(files.contents(at: url.path)), as: UTF8.self))
        try files.write(Data(edited.utf8), to: url)

        #expect(try controller.apply(fast: false, state: &state) == .userTookOver("\"flex\""))
        #expect(!state.managing)
        #expect(state.pausedForUser)
        // Later readings that want Fast must not override the user's choice.
        #expect(try controller.apply(fast: true, state: &state) == .unchanged)
        let after = String(decoding: try #require(files.contents(at: url.path)), as: UTF8.self)
        #expect(after == edited)
    }

    @Test("never touches a Fast mode the user turned on")
    func respectsUserFast() throws {
        let text = "service_tier = \"fast\"\n"
        let files = MemoryFileStore([url.path: Data(text.utf8)])
        let controller = CodexSpeedController(files: files, configURL: url)
        var state = CodexSpeedState()
        #expect(try controller.apply(fast: true, state: &state) == .unchanged)
        #expect(try controller.apply(fast: false, state: &state) == .unchanged)
        #expect(files.contents(at: url.path) == Data(text.utf8))
    }

    @Test("creates the setting when there is no config yet, and removes it after")
    func noConfig() throws {
        let files = MemoryFileStore()
        let controller = CodexSpeedController(files: files, configURL: url)
        var state = CodexSpeedState()
        _ = try controller.apply(fast: true, state: &state)
        let created = String(decoding: try #require(files.contents(at: url.path)), as: UTF8.self)
        #expect(created.contains("service_tier = \"fast\""))
        _ = try controller.apply(fast: false, state: &state)
        let after = String(decoding: try #require(files.contents(at: url.path)), as: UTF8.self)
        #expect(!after.contains("service_tier"))
        #expect(!after.contains("fast_mode"))
    }

    @Test("persists what it changed")
    func stateRoundTrip() throws {
        let files = MemoryFileStore()
        let store = CodexPacingStore(files: files, url: URL(fileURLWithPath: "/s/codex-pacing.json"))
        var state = CodexPacingState()
        state.speed.managing = true
        state.speed.originalServiceTier = "\"default\""
        state.history.record([codex("a", used: 0.4, resetIn: hour)], fast: true, at: now)
        try store.save(state)
        #expect(store.load() == state)
    }
}

@Suite("Credit guard")
struct CreditBurnTests {
    private func line(_ at: Date, used: Double, balance: String?, resetsAt: Date) -> String {
        var limits: [String: Any] = [
            "primary": ["used_percent": used, "window_minutes": 10080, "resets_at": resetsAt.timeIntervalSince1970],
            "plan_type": "pro",
        ]
        if let balance { limits["credits"] = ["has_credits": true, "balance": balance] }
        let object: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: at),
            "type": "event_msg",
            "payload": ["type": "token_count", "rate_limits": limits],
        ]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func sessions(_ files: [String: [String]], modified: Date) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("credit-burn-\(UUID().uuidString)", isDirectory: true)
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: modified)
        let folder = root
            .appendingPathComponent(String(format: "%04d", parts.year!))
            .appendingPathComponent(String(format: "%02d", parts.month!))
            .appendingPathComponent(String(format: "%02d", parts.day!))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, lines) in files {
            let url = folder.appendingPathComponent(name)
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return root
    }

    @Test("finds a session paying with credits after the allowance ran out, and names its account")
    func detectsBurn() throws {
        let reset = now + 20 * hour
        let clock = Date()
        let spent = codex("gmail", used: 1, resetIn: 20 * hour)
        let root = try sessions([
            "rollout-a.jsonl": [
                line(clock - 50 * 60, used: 99, balance: "30460.5", resetsAt: reset),
                line(clock - 40 * 60, used: 100, balance: "30460.5", resetsAt: reset),
                line(clock - 20 * 60, used: 100, balance: "29800.0", resetsAt: reset),
                line(clock - 5 * 60, used: 100, balance: "29277.0", resetsAt: reset),
            ],
            "rollout-b.jsonl": [
                line(clock - 30 * 60, used: 40, balance: "48000", resetsAt: now + 40 * hour),
                line(clock - 2 * 60, used: 41, balance: "48000", resetsAt: now + 40 * hour),
            ],
        ], modified: clock)
        defer { try? FileManager.default.removeItem(at: root) }

        let burns = CreditBurnDetector(sessionsDirectory: root).burns(statuses: [spent], now: clock)
        let burn = try #require(burns.first)
        #expect(burns.count == 1)
        #expect(burn.accountLabel == "gmail")
        #expect(burn.sessions == 1)
        #expect(abs(burn.creditsSpent - 1183.5) < 0.01)
    }

    @Test("ignores sessions that stopped writing")
    func ignoresIdle() throws {
        let clock = Date()
        let reset = now + 20 * hour
        let root = try sessions([
            "rollout-a.jsonl": [
                line(clock - 50 * 60, used: 100, balance: "100", resetsAt: reset),
                line(clock - 40 * 60, used: 100, balance: "50", resetsAt: reset),
            ]
        ], modified: clock - 40 * 60)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(CreditBurnDetector(sessionsDirectory: root).burns(statuses: [], now: clock).isEmpty)
    }

    @Test("does not count credit changes while allowance remained")
    func belowLimit() {
        let reset = now + hour
        let readings = CreditBurnDetector.readings(in: [
            line(now - 600, used: 90, balance: "100", resetsAt: reset),
            line(now - 300, used: 100, balance: "100", resetsAt: reset),
        ].joined(separator: "\n"))
        #expect(CreditBurnDetector.creditsSpent(readings, now: now) == 0)
    }
}

@Suite("One-shot runs")
struct OneShotTests {
    @Test("recognizes scripted runs that must never be handed off")
    func recognizesOneShot() {
        #expect(RelayArguments.isOneShot(provider: .codex, arguments: ["exec", "-s", "x", "do it"]))
        #expect(RelayArguments.isOneShot(provider: .codex, arguments: ["-c", "a=b", "--model", "m", "exec", "go"]))
        #expect(RelayArguments.isOneShot(provider: .codex, arguments: ["e", "go"]))
        #expect(!RelayArguments.isOneShot(provider: .codex, arguments: ["--yolo"]))
        #expect(!RelayArguments.isOneShot(provider: .codex, arguments: ["resume", "abc"]))
        #expect(!RelayArguments.isOneShot(provider: .codex, arguments: ["-c", "exec", "hi"]))
        #expect(RelayArguments.isOneShot(provider: .claude, arguments: ["-p", "hi"]))
        #expect(!RelayArguments.isOneShot(provider: .claude, arguments: ["--dangerously-skip-permissions"]))
    }

    @Test("reads a live process's arguments from the kernel")
    func readsOwnArguments() throws {
        let arguments = try #require(RelayController.processArguments(getpid()))
        #expect(arguments == CommandLine.arguments)
    }

    @Test("handoff skips scripted runs and sessions already asked or already there")
    func handoffSkips() throws {
        let runtime = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runtime) }
        let source = StoredAccount(provider: .codex, label: "old", identity: AccountIdentity(accountUUID: "old"))
        let target = StoredAccount(provider: .codex, label: "new", identity: AccountIdentity(accountUUID: "new"))
        try RelayFiles.write(
            RelaySession(relayPID: 101, childPID: 102, provider: .codex, accountKey: "old"),
            to: RelayPaths.session(101, in: runtime))
        try RelayFiles.write(
            RelaySession(relayPID: 201, childPID: 202, provider: .codex, accountKey: "old"),
            to: RelayPaths.session(201, in: runtime))
        let live: Set<Int32> = [101, 201]
        let controller = RelayController(
            runtimeDirectory: runtime,
            signal: { pid, _ in live.contains(pid) ? 0 : -1 },
            isRelayProcess: { live.contains($0) },
            processArguments: { pid in
                switch pid {
                case 102: ["codex", "--yolo"]
                case 202: ["codex", "exec", "run the job"]
                default: nil
                }
            })

        #expect(controller.queueHandoff(from: source, to: target) == 1)
        // Asked once; asking again changes nothing.
        #expect(controller.queueHandoff(from: source, to: target) == 0)
        let pending = try RelayFiles.read(RelaySession.self, from: RelayPaths.session(101, in: runtime))
        #expect(pending.pendingAccountKey == "new")
        let job = try RelayFiles.read(RelaySession.self, from: RelayPaths.session(201, in: runtime))
        #expect(job.pendingAccountKey == nil)
    }
}
