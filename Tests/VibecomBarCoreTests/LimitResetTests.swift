import Foundation
import Testing

@testable import VibecomBarCore

@Suite("Limit resets")
struct LimitResetTests {
    /// Trimmed from a real Max account's `/api/oauth/usage?cedar_ember=1` reply.
    static let claudeUsage = #"""
    {"seven_day":{"utilization":92,"resets_at":"2026-11-18T01:00:00+00:00"},
     "cedar_ember":{"eligible":true,"ineligible_reason":null,"at_limit":false,"exhausted":[],
      "grants":[
       {"id":"full-reset-2611","label":"One full limit reset (November 2026)","resets_total":1,
        "resets_left":1,"starts_at":"2026-11-10T21:30:00+00:00","ends_at":"2026-12-10T22:00:00+00:00",
        "clears":["seven_day","seven_day_overage_included"],"paused":false,"usable_now":true,
        "use_requires_limit":false,"percent_used":{"seven_day":92},"blocking":[],"type":"weekly",
        "unavailable_reason":null,"gives_back_weekly":false},
       {"id":"launch-2610-fable","label":"New model launch: one Fable reset","resets_total":1,
        "resets_left":1,"ends_at":"2027-03-09T07:59:00+00:00","clears":["seven_day_overage_included"],
        "paused":false,"usable_now":true,"type":"full","gives_back_weekly":true},
       {"id":"spent-one","label":"Used","resets_total":1,"resets_left":0,"usable_now":true},
       {"id":"paused-one","label":"Paused","resets_total":1,"resets_left":1,"paused":true},
       {"id":"Bad ID!","label":"Malformed","resets_total":1,"resets_left":1}
      ],
      "next_grant_id":"full-reset-2611","weekly_resets_at":"2026-11-18T01:00:00+00:00"}}
    """#

    @Test("reads Claude's grants from the usage reply and drops spent, paused and malformed ones")
    func readsClaudeGrants() throws {
        let snapshot = try ClaudeUsageParser.snapshot(from: Data(Self.claudeUsage.utf8), fetchedAt: Date())
        let resets = try #require(snapshot.limitResets)
        #expect(resets.map(\.id) == ["full-reset-2611", "launch-2610-fable"])
        #expect(resets[0].kind == .full)
        #expect(resets[0].shortName == "full limit reset")
        #expect(resets[0].expiresAt == ISO8601.date(from: "2026-12-10T22:00:00+00:00"))
        #expect(resets[0].usableNow)
        // Typed "full" on the wire, but it only gives back what Fable used.
        #expect(resets[1].kind == .model)
        #expect(resets[1].effect(for: .claude).contains("Fable"))
    }

    @Test("an account not offered resets has none")
    func ineligibleClaude() throws {
        let json = #"{"cedar_ember":{"eligible":false,"ineligible_reason":"surface","grants":[]}}"#
        let snapshot = try ClaudeUsageParser.snapshot(from: Data(json.utf8), fetchedAt: Date())
        #expect(snapshot.limitResets == nil)
        let none = try ClaudeUsageParser.snapshot(from: Data("{}".utf8), fetchedAt: Date())
        #expect(none.limitResets == nil)
    }

    @Test("reads what using a Claude reset did")
    func claudeOutcomes() throws {
        func outcome(_ json: String) throws -> LimitResetOutcome {
            try ClaudeLimitResets.outcome(from: Data(json.utf8))
        }
        #expect(try outcome(#"{"result":"reset","resets_left":0}"#) == .reset(remaining: 0))
        #expect(try outcome(#"{"result":"not_limited"}"#) == .notLimited)
        #expect(try outcome(#"{"result":"already_used"}"#) == .alreadyUsed)
        #expect(try outcome(#"{"result":"cooldown","cooldown_until":"2026-11-16T00:00:00Z"}"#)
            == .cooldown(until: ISO8601.date(from: "2026-11-16T00:00:00Z")))
        // What Anthropic answered to an unknown grant id.
        #expect(try outcome(#"{"result":"ineligible","reason":"unknown_grant","reset":false}"#)
            == .unavailable("unknown_grant"))
        #expect(try outcome(#"{"result":"reset"}"#).succeeded)
        #expect(!(try outcome(#"{"result":"not_limited"}"#).succeeded))
    }

    @Test("spends a Claude reset the way Claude Code does")
    func claudeClaimRequest() async throws {
        let http = StubHTTPClient(json: #"{"result":"reset","resets_left":0}"#)
        let service = UsageService(http: http, claudeUserAgent: "claude-cli/9.9.9 (external, cli)")
        let outcome = try await service.useLimitReset(
            claude: ClaudeCredentials(accessToken: "at-1", scopes: ["user:profile"]),
            organizationUUID: "org-1", grantID: "full-reset-2611", requestID: "req-1")
        #expect(outcome == .reset(remaining: 0))

        let request = try #require(http.sent.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString
            == "https://api.anthropic.com/api/organizations/org-1/reset_rate_limits")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer at-1")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "claude-cli/9.9.9 (external, cli)")
        let httpBody = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: httpBody) as? [String: String])
        #expect(body == ["program": "cedar_ember", "grant_id": "full-reset-2611", "request_id": "req-1"])
    }

    @Test("refuses to send a malformed grant id")
    func rejectsBadGrantID() async throws {
        let http = StubHTTPClient(json: "{}")
        let service = UsageService(http: http)
        await #expect(throws: UsageError.self) {
            _ = try await service.useLimitReset(
                claude: ClaudeCredentials(accessToken: "at", scopes: []),
                organizationUUID: "org", grantID: "../../x", requestID: "r")
        }
        #expect(http.sent.isEmpty)
    }

    @Test("lists Codex credits, soonest to expire first, and only available ones")
    func readsCodexCredits() throws {
        let json = #"""
        {"available_count":2,"credits":[
         {"id":"RateLimitResetCredit_late","reset_type":"codex_rate_limits","is_supported_by_plan":true,
          "status":"available","granted_at":"2026-11-12T22:36:24Z","expires_at":"2026-12-12T22:36:24Z","title":"Full reset"},
         {"id":"RateLimitResetCredit_used","status":"redeemed","granted_at":"2026-10-01T00:00:00Z"},
         {"id":"RateLimitResetCredit_soon","reset_type":"codex_rate_limits","is_supported_by_plan":true,
          "status":"available","granted_at":"2026-10-31T20:09:25.167606Z","expires_at":"2026-11-30T20:09:25.167606Z","title":"Full reset"}
        ]}
        """#
        let credits = try CodexLimitResets.credits(from: Data(json.utf8))
        #expect(credits.map(\.id) == ["RateLimitResetCredit_soon", "RateLimitResetCredit_late"])
        #expect(credits[0].expiresAt != nil)
    }

    @Test("spends a Codex credit by id and reads the answer")
    func codexConsume() async throws {
        let http = StubHTTPClient(json: #"{"code":"reset","windows_reset":1}"#)
        let service = UsageService(http: http)
        let credentials = CodexCredentials(
            idToken: "", accessToken: "at-2", refreshToken: "rt", accountID: "acct-9")
        let outcome = try await service.useLimitReset(
            codex: credentials, creditID: "RateLimitResetCredit_soon", requestID: "req-2")
        #expect(outcome == .reset(remaining: nil))

        let request = try #require(http.sent.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url == CodexLimitResets.consumeURL)
        #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "acct-9")
        let httpBody = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: httpBody) as? [String: String])
        #expect(body == ["redeem_request_id": "req-2", "credit_id": "RateLimitResetCredit_soon"])

        for (code, expected) in [
            ("nothing_to_reset", LimitResetOutcome.notLimited), ("no_credit", .noneLeft),
            ("already_redeemed", .alreadyUsed),
        ] {
            #expect(try CodexLimitResets.outcome(from: Data(#"{"code":"\#(code)"}"#.utf8)) == expected)
        }
    }

    @Test("Codex's reset count becomes one entry that spends the soonest credit")
    func codexSummary() throws {
        let snapshot = UsageSnapshot(
            provider: .codex, windows: [], plan: nil, email: nil, accountID: nil, fetchedAt: Date(),
            resetCredits: ResetCredits(available: 3, usableNow: 0))
        let resets = try #require(snapshot.limitResets)
        #expect(resets.count == 1)
        #expect(resets[0].id.isEmpty)
        #expect(resets[0].remaining == 3)
        #expect(!resets[0].usableNow)
        #expect(CodexLimitResets.summary(ResetCredits(available: 0, usableNow: 0)) == nil)
    }

    @Test("names itself as the newest installed Claude Code")
    func claudeCodeVersion() {
        #expect(ClaudeCodeClient.newest(["2.1.280", "2.1.325", "2.1.319", ".DS_Store", "2.1.99"]) == "2.1.325")
        #expect(ClaudeCodeClient.newest(["10.0.0", "9.9.9"]) == "10.0.0")
        #expect(ClaudeCodeClient.newest([]) == nil)
        #expect(ClaudeCodeClient.installedVersion(
            versionsDirectory: URL(fileURLWithPath: "/nonexistent")) == ClaudeCodeClient.fallbackVersion)
    }

    @Test("explains each outcome without blaming the user")
    func messages() {
        #expect(LimitResetOutcome.reset(remaining: 0).message(for: "a@b.c") == "Reset a@b.c's limits. 0 left of that kind.")
        #expect(LimitResetOutcome.notLimited.message(for: "a@b.c").contains("was kept"))
        #expect(LimitResetOutcome.unavailable("unknown_grant").message(for: "a@b.c").contains("unknown grant"))
    }
}

@Suite("Limit resets in the log")
struct LimitResetLogTests {
    @Test("each account's log line says how many resets it holds")
    func logsResetCount() {
        let account = StoredAccount(
            provider: .codex, label: "a@b.c", identity: AccountIdentity(email: "a@b.c"))
        let snapshot = UsageSnapshot(
            provider: .codex, windows: [], plan: nil, email: nil, accountID: nil, fetchedAt: Date(),
            resetCredits: ResetCredits(available: 3, usableNow: 1))
        let line = AutoSwapPlanner.logLine(for: AccountStatus(account: account, snapshot: snapshot))
        #expect(line.hasSuffix("| 3 limit resets"))
    }
}
