import Darwin
import Foundation
import Testing

@testable import VibecomBarCore

@Suite("Claude token override sessions")
struct TokenOverrideTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibecom-token-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func claude(_ email: String, uuid: String) -> StoredAccount {
        StoredAccount(
            provider: .claude, label: email,
            identity: AccountIdentity(email: email, accountUUID: uuid))
    }

    /// Relays 1xx are live; children in `tokenChildren` run on the token.
    private func controller(runtime: URL, tokenChildren: Set<Int32>, signals: Box) -> RelayController {
        RelayController(
            runtimeDirectory: runtime,
            signal: { pid, signal in
                if signal == SIGUSR1 { signals.append(pid) }
                return (100..<200).contains(pid) ? 0 : -1
            },
            isRelayProcess: { (100..<200).contains($0) },
            processArguments: { _ in ["claude"] },
            processHasTokenOverride: { tokenChildren.contains($0) })
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var pids: [Int32] = []
        func append(_ pid: Int32) { lock.withLock { pids.append(pid) } }
        var all: [Int32] { lock.withLock { pids.sorted() } }
    }

    private func write(_ session: RelaySession, in runtime: URL) throws {
        try RelayFiles.write(session, to: RelayPaths.session(session.relayPID, in: runtime))
    }

    @Test("token sessions are counted as movable or stranded by their relay's age")
    func countsTokenSessions() throws {
        let runtime = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: runtime) }
        // New relay, started with the token.
        try write(RelaySession(relayPID: 101, childPID: 1101, provider: .claude, usesTokenOverride: true), in: runtime)
        // Old relay: no field, child still has the token.
        try write(RelaySession(relayPID: 102, childPID: 1102, provider: .claude, accountKey: "keychain"), in: runtime)
        // Old relay, child without the token.
        try write(RelaySession(relayPID: 103, childPID: 1103, provider: .claude, accountKey: "keychain"), in: runtime)
        // New relay that already moved its session.
        try write(RelaySession(relayPID: 104, childPID: 1104, provider: .claude, accountKey: "b", usesTokenOverride: false), in: runtime)
        // Codex never counts.
        try write(RelaySession(relayPID: 105, childPID: 1105, provider: .codex), in: runtime)

        let relay = controller(
            runtime: runtime, tokenChildren: [1101, 1102, 1104, 1105], signals: Box())
        let counts = relay.tokenOverrideSessions()
        #expect(counts.movable == 1)
        #expect(counts.stranded == 1)
    }

    @Test("token sessions move to the active account once; others are left to normal handoff")
    func movesTokenSessions() throws {
        let runtime = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: runtime) }
        try write(RelaySession(relayPID: 101, childPID: 1101, provider: .claude, usesTokenOverride: true), in: runtime)
        try write(RelaySession(relayPID: 102, childPID: 1102, provider: .claude, accountKey: "keychain"), in: runtime)
        try write(RelaySession(relayPID: 103, childPID: 1103, provider: .claude, accountKey: "a", usesTokenOverride: false), in: runtime)

        let signals = Box()
        let relay = controller(runtime: runtime, tokenChildren: [1101, 1102], signals: signals)
        let active = claude("active@example.com", uuid: "active")

        #expect(relay.queueTokenHandoff(to: active) == 1)
        #expect(signals.all == [101])
        let command = try RelayFiles.read(RelayCommand.self, from: RelayPaths.command(101, in: runtime))
        #expect(command == RelayCommand(accountKey: "active", label: "active@example.com"))
        // Asking again before it moves would print "switch queued" twice.
        #expect(relay.queueTokenHandoff(to: active) == 0)
        #expect(relay.queueTokenHandoff(to: StoredAccount(
            provider: .codex, label: "x", identity: AccountIdentity(email: "x", accountUUID: "x"))) == 0)
    }

    @Test("a normal switch skips token sessions even when an old relay recorded the Keychain login")
    func normalHandoffSkipsTokenSessions() throws {
        let runtime = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: runtime) }
        try write(RelaySession(relayPID: 101, childPID: 1101, provider: .claude, accountKey: "old"), in: runtime)
        try write(RelaySession(relayPID: 102, childPID: 1102, provider: .claude, accountKey: "old"), in: runtime)

        let signals = Box()
        let relay = controller(runtime: runtime, tokenChildren: [1101], signals: signals)
        let count = relay.queueHandoff(from: claude("old@example.com", uuid: "old"), to: claude("new@example.com", uuid: "new"))
        #expect(count == 1)
        #expect(signals.all == [102])
    }

    @Test("sessions written by older relays still decode")
    func decodesOldSessionFiles() throws {
        let json = #"{"relayPID":7,"provider":"claude","isIdle":true,"updatedAt":"2026-11-14T00:00:00Z","accountKey":"k"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let session = try decoder.decode(RelaySession.self, from: Data(json.utf8))
        #expect(session.usesTokenOverride == nil)
        #expect(session.accountKey == "k")
    }

    @Test("reads argv and environment names from the kernel's layout")
    func parsesProcArgs() throws {
        var buffer: [UInt8] = []
        withUnsafeBytes(of: Int32(2).littleEndian) { buffer += $0 }
        func add(_ text: String) { buffer += Array(text.utf8) + [0] }
        add("/usr/local/bin/claude")
        buffer += [0, 0, 0]
        add("claude")
        add("")  // An empty argument is still an argument.
        add("HOME=/Users/me")
        add("CLAUDE_CODE_OAUTH_TOKEN=secret")
        add("")
        add("ptr_munge=")

        let parsed = try #require(RelayController.parseProcArgs(buffer))
        #expect(parsed.arguments == ["claude", ""])
        #expect(parsed.environment == ["HOME=/Users/me", "CLAUDE_CODE_OAUTH_TOKEN=secret"])
    }

    @Test("reads this process's environment names")
    func readsOwnEnvironment() throws {
        let names = try #require(RelayController.processEnvironmentNames(getpid()))
        #expect(names.contains("PATH"))
        #expect(!names.contains(where: { $0.contains("=") }))
    }

    @Test("reports a tmux server that still has the token")
    func reportsTmux() throws {
        let home = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let sources = ClaudeTokenOverride.sources(environment: [:], home: home, tmuxHasIt: { true })
        #expect(sources.count == 1)
        #expect(sources[0].hasPrefix("the tmux server"))
        #expect(ClaudeTokenOverride.tmuxFix == "tmux set-environment -g -u CLAUDE_CODE_OAUTH_TOKEN")
    }
}
