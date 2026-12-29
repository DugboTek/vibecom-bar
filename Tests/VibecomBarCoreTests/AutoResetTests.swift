import Foundation
import Testing

@testable import VibecomBarCore

@Suite("Auto reset")
struct AutoResetTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func status(
        _ label: String, used: Double, fable: Double = 0, resetsIn days: Double,
        resets: [LimitReset] = [], provider: Provider = .claude, active: Bool = false,
        error: AccountError? = nil
    ) -> AccountStatus {
        let reset = now.addingTimeInterval(days * 86400)
        let windows = [
            UsageWindow(id: "w", label: "Weekly (all models)", kind: .weekly, usedFraction: used, resetsAt: reset),
            UsageWindow(id: "f", label: "Weekly (Fable)", kind: .weeklyModel, usedFraction: fable, resetsAt: reset),
        ]
        return AccountStatus(
            account: StoredAccount(provider: provider, label: label, identity: AccountIdentity(email: label)),
            snapshot: UsageSnapshot(
                provider: provider, windows: windows, plan: nil, email: nil, accountID: nil,
                fetchedAt: now, limitResets: resets),
            error: error, isActive: active)
    }

    func full(_ id: String, expiresIn days: Double) -> LimitReset {
        LimitReset(
            id: id, kind: .full, title: "Full", remaining: 1,
            expiresAt: now.addingTimeInterval(days * 86400), usableNow: true)
    }

    let fable = LimitReset(id: "fable", kind: .model, title: "Fable", remaining: 1, expiresAt: nil, usableNow: true)

    @Test("waits while any account still has room")
    func waitsForEveryAccount() {
        let sola = status("sola", used: 0.84, fable: 1, resetsIn: 5, resets: [full("r", expiresIn: 20)])
        let accounts = [
            status("sdugbo", used: 1, resetsIn: 1.7),
            sola,
            status("sd", used: 0.99, resetsIn: 1.9, active: true),  // 99% is not 99.9%
        ]
        #expect(AutoResetPlanner.decisions(in: accounts, enabled: [sola.id], now: now).isEmpty)
    }

    @Test("once all are spent, resets the opted-in account with the furthest weekly reset")
    func firesWhenAllSpent() {
        let sola = status("sola", used: 0.84, fable: 1, resetsIn: 5,
                          resets: [fable, full("late", expiresIn: 90), full("soon", expiresIn: 20)])
        let sdugbo = status("sdugbo", used: 1, resetsIn: 1.7, resets: [full("x", expiresIn: 30)])
        let accounts = [sdugbo, sola, status("sd", used: 1, resetsIn: 1.9, active: true)]

        #expect(AutoResetPlanner.decisions(in: accounts, enabled: [sola.id, sdugbo.id], now: now,
                                           claudeModel: "opus").isEmpty)
        let decisions = AutoResetPlanner.decisions(in: accounts, enabled: [sola.id, sdugbo.id], now: now,
                                                   claudeModel: "fable")
        #expect(decisions.count == 1)
        #expect(decisions.first?.account.label == "sola")
        // A full reset, never the Fable one, and the one that expires first.
        #expect(decisions.first?.reset.id == "soon")
    }

    @Test("only touches accounts that were opted in")
    func onlyOptedIn() {
        let sola = status("sola", used: 1, resetsIn: 5, resets: [full("r", expiresIn: 20)])
        let other = status("other", used: 1, resetsIn: 6, resets: [full("o", expiresIn: 20)])
        #expect(AutoResetPlanner.decisions(in: [sola, other], enabled: [], now: now).isEmpty)
        #expect(AutoResetPlanner.decisions(in: [sola, other], enabled: [sola.id], now: now)
            .first?.account.label == "sola")
    }

    @Test("never uses a Fable reset")
    func skipsModelResets() {
        let sola = status("sola", used: 1, resetsIn: 5, resets: [fable])
        #expect(AutoResetPlanner.decisions(in: [sola], enabled: [sola.id], now: now).isEmpty)
        #expect(AutoResetPlanner.explanation(in: [sola], enabled: [sola.id], now: now)
            == ["Auto reset: Claude Code sola has no full limit reset to use."])
    }

    @Test("waits out a weekly reset under an hour away instead of spending a reset")
    func skipsImminentReset() {
        let sola = status("sola", used: 1, resetsIn: 0.5 / 24, resets: [full("r", expiresIn: 20)])
        #expect(AutoResetPlanner.decisions(in: [sola], enabled: [sola.id], now: now).isEmpty)
    }

    @Test("an account that needs signing in again doesn't hold it back")
    func ignoresSignedOut() {
        let sola = status("sola", used: 1, resetsIn: 5, resets: [full("r", expiresIn: 20)])
        let signedOut = status("gone", used: 0.1, resetsIn: 3, error: .needsLogin)
        #expect(AutoResetPlanner.decisions(in: [sola, signedOut], enabled: [sola.id], now: now).count == 1)
    }

    @Test("Codex accounts are decided separately from Claude")
    func perProvider() {
        let sola = status("sola", used: 1, resetsIn: 5, resets: [full("r", expiresIn: 20)])
        let codex = status("codex", used: 0.2, resetsIn: 3, provider: .codex)
        #expect(AutoResetPlanner.decisions(in: [sola, codex], enabled: [sola.id], now: now).count == 1)
    }

    @Test("the opt-in list survives a save and older preference files")
    func preferencesRoundTrip() throws {
        var preferences = Preferences()
        let id = UUID()
        preferences.autoResetAccountIDs = [id]
        let data = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(Preferences.self, from: data).autoResetAccountIDs == [id])
        #expect(try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8)).autoResetAccountIDs.isEmpty)
    }
}
