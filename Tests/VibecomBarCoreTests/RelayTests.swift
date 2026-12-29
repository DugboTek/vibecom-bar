import Darwin
import Foundation
import Testing

@testable import VibecomBarCore

@Suite("Vibecom Relay")
struct RelayTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibecom-relay-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func account(_ provider: Provider, _ email: String, uuid: String? = nil) -> StoredAccount {
        StoredAccount(
            provider: provider, label: email,
            identity: AccountIdentity(email: email, accountUUID: uuid))
    }

    private func waitUntil(
        timeout: TimeInterval = 3, _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw RelayTestError.timedOut
    }

    private enum RelayTestError: Error { case timedOut }

    @Test("Codex transcript fallback waits for a fresh completed turn")
    func codexTranscriptCompletion() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("thread.jsonl")
        let started = #"{"timestamp":"2026-12-23T02:00:00.000Z","type":"event_msg","payload":{"type":"task_started"}}"#
        let completed = #"{"timestamp":"2026-12-23T02:00:05.000Z","type":"event_msg","payload":{"type":"task_complete"}}"#
        let later = #"{"timestamp":"2026-12-23T02:00:06.000Z","type":"event_msg","payload":{"type":"task_started"}}"#
        let boundary = try #require(ISO8601DateFormatter().date(from: "2026-12-23T01:59:59Z"))
        try Data("\(started)\n".utf8).write(to: file)
        #expect(CodexTurnBoundary.completion(in: file, after: boundary) == nil)
        try Data("\(started)\n\(completed)\n".utf8).write(to: file)
        #expect(CodexTurnBoundary.completion(in: file, after: boundary) != nil)
        #expect(CodexTurnBoundary.completion(in: file, after: boundary.addingTimeInterval(10)) == nil)
        try Data("\(started)\n\(completed)\n\(later)\n".utf8).write(to: file)
        #expect(CodexTurnBoundary.completion(in: file, after: boundary) == nil)
        try Data("\(started)\n\(completed)\n{".utf8).write(to: file)
        #expect(CodexTurnBoundary.completion(in: file, after: boundary) == nil)
    }

    @Test("Only local interactive Codex launches are isolated from the daemon")
    func localCodexLaunches() {
        #expect(RelayArguments.isLocalCodexTUI(["-C", "/tmp/work", "resume", "thread"]))
        #expect(RelayArguments.isLocalCodexTUI(["--model", "exec", "prompt text"]))
        #expect(!RelayArguments.isLocalCodexTUI(["-C", "/tmp/work", "exec", "prompt"]))
        #expect(!RelayArguments.isLocalCodexTUI(["resume", "thread", "--remote=unix://"]))
        #expect(!RelayArguments.isLocalCodexTUI(["--version"]))
    }

    @Test("A stale daemon PID routes only to a unique legacy relay for that thread")
    func staleDaemonHookRouting() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = RelayController(
            runtimeDirectory: root, signal: { _, _ in 0 }, isRelayProcess: { $0 != 91 })
        var session = RelaySession(relayPID: 92, childPID: 102, provider: .codex, sessionID: "thread")
        let file = RelayPaths.session(92, in: root)
        try RelayFiles.write(session, to: file)
        #expect(controller.codexHookRecipient(
            inheritedPID: 91, childRunID: nil, sessionID: "thread")?.relayPID == 92)
        #expect(controller.codexHookRecipient(
            inheritedPID: 91, childRunID: nil, sessionID: "other") == nil)
        let duplicate = RelayPaths.session(93, in: root)
        try RelayFiles.write(
            RelaySession(relayPID: 93, childPID: 103, provider: .codex, sessionID: "thread"),
            to: duplicate)
        #expect(controller.codexHookRecipient(
            inheritedPID: 91, childRunID: nil, sessionID: "thread") == nil)
        try FileManager.default.removeItem(at: duplicate)
        session.childRunID = UUID()
        try RelayFiles.write(session, to: file)
        #expect(controller.codexHookRecipient(
            inheritedPID: 91, childRunID: nil, sessionID: "thread") == nil)
        #expect(controller.codexHookRecipient(
            inheritedPID: 92, childRunID: UUID(), sessionID: "thread") == nil)
        #expect(controller.codexHookRecipient(
            inheritedPID: 92, childRunID: session.childRunID, sessionID: "new-thread")?.relayPID == 92)
    }

    @Test("Codex resume keeps launch flags and never replays the prompt")
    func codexResumeArguments() {
        let result = RelayArguments.resume(
            provider: .codex, sessionID: "new-thread",
            original: ["-C", "/tmp/project", "build the thing"])
        #expect(result == ["resume", "new-thread", "-C", "/tmp/project"])

        let existing = RelayArguments.resume(
            provider: .codex, sessionID: "replacement",
            original: ["resume", "old-thread", "--full-auto"])
        #expect(existing == ["resume", "replacement", "--full-auto"])

        let xirp = RelayArguments.resume(
            provider: .codex, sessionID: "replacement",
            original: ["-c", "check_for_update_on_startup=false", "resume", "old-thread",
                       "--no-alt-screen", "--model", "gpt-6-sol", "Reply with READY"])
        #expect(xirp == ["-c", "check_for_update_on_startup=false", "resume", "replacement",
                         "--no-alt-screen", "--model", "gpt-6-sol"])
    }

    @Test("Claude resume keeps launch flags and never replays the prompt")
    func claudeResumeArguments() {
        let result = RelayArguments.resume(
            provider: .claude, sessionID: "new-session",
            original: ["--model", "opus", "finish this task"])
        #expect(result == ["--resume", "new-session", "--model", "opus"])

        let existing = RelayArguments.resume(
            provider: .claude, sessionID: "replacement",
            original: ["--resume", "old-session", "--permission-mode", "plan"])
        #expect(existing == ["--resume", "replacement", "--permission-mode", "plan"])

        let withPrompt = RelayArguments.resume(
            provider: .claude, sessionID: "replacement",
            original: ["--model", "sonnet", "--resume", "old-session", "--permission-mode", "plan",
                       "Reply with READY"])
        #expect(withPrompt == ["--model", "sonnet", "--resume", "replacement",
                               "--permission-mode", "plan"])
    }

    @Test("handoff finds only live matching sessions and writes a private command")
    func queuesMatchingHandoff() throws {
        let runtime = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: runtime) }
        let source = account(.codex, "old@example.com", uuid: "old-id")
        let target = account(.codex, "new@example.com", uuid: "new-id")
        try RelayFiles.write(
            RelaySession(relayPID: 101, provider: .codex, accountKey: "old-id"),
            to: RelayPaths.session(101, in: runtime))
        try RelayFiles.write(
            RelaySession(relayPID: 202, provider: .claude, accountKey: "old-id"),
            to: RelayPaths.session(202, in: runtime))
        try RelayFiles.write(
            RelayCommand(accountKey: nil, label: "not a session"),
            to: RelayPaths.command(303, in: runtime))

        let controller = RelayController(
            runtimeDirectory: runtime,
            signal: { pid, signal in
                (pid == 101 && (signal == 0 || signal == SIGUSR1)) ? 0 : -1
            },
            isRelayProcess: { $0 == 101 })
        #expect(controller.queueHandoff(from: source, to: target) == 1)

        let command = try RelayFiles.read(
            RelayCommand.self, from: RelayPaths.command(101, in: runtime))
        #expect(command == RelayCommand(accountKey: "new-id", label: "new@example.com"))
        let attributes = try FileManager.default.attributesOfItem(
            atPath: RelayPaths.command(101, in: runtime).path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("installer is reversible and preserves existing Codex hooks")
    func installerRoundTrip() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let helper = root.appendingPathComponent("VibecomRelay")
        let plugin = root.appendingPathComponent("plugin", isDirectory: true)
        let hooks = root.appendingPathComponent("codex/hooks.json")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("helper".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        for name in ["codex", "claude"] {
            let target = root.appendingPathComponent("real-\(name)")
            try Data(name.utf8).write(to: target)
            try FileManager.default.createSymbolicLink(
                at: bin.appendingPathComponent(name), withDestinationURL: target)
        }
        try FileManager.default.createDirectory(at: hooks.deletingLastPathComponent(), withIntermediateDirectories: true)
        let originalHooks = """
        {"hooks":{"Stop":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}
        """
        try Data(originalHooks.utf8).write(to: hooks)

        let installer = RelayInstaller(
            relayExecutable: helper, claudePlugin: plugin,
            binDirectory: bin, codexHooksURL: hooks)
        try installer.install()
        #expect(installer.isInstalled)
        let installedHooks = try String(contentsOf: hooks, encoding: .utf8)
        #expect(installedHooks.contains("keep-me"))
        #expect(installedHooks.contains("boundary codex idle"))

        try installer.uninstall()
        #expect(!installer.isInstalled)
        #expect(FileManager.default.fileExists(atPath: bin.appendingPathComponent("codex").path))
        let restoredHooks = try String(contentsOf: hooks, encoding: .utf8)
        #expect(restoredHooks.contains("keep-me"))
        #expect(!restoredHooks.contains("boundary codex"))
    }

    @Test("moving the app updates relay links and hooks without replacing CLI backups")
    func installerMovesToNewBundle() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let plugin = root.appendingPathComponent("plugin", isDirectory: true)
        let hooks = root.appendingPathComponent("codex/hooks.json")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hooks.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"hooks\":{\"Stop\":[{\"hooks\":[{\"command\":\"keep-me\"}]}]}}".utf8)
            .write(to: hooks)
        for name in ["codex", "claude"] {
            let original = root.appendingPathComponent("original-\(name)")
            try Data(name.utf8).write(to: original)
            try FileManager.default.createSymbolicLink(
                at: bin.appendingPathComponent(name), withDestinationURL: original)
        }

        func helper(_ version: String) throws -> URL {
            let executable = root.appendingPathComponent(version)
                .appendingPathComponent("Vibecom Bar.app/Contents/MacOS/VibecomRelay")
            try FileManager.default.createDirectory(
                at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(version.utf8).write(to: executable)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: executable.path)
            return executable
        }

        let oldHelper = try helper("old")
        let newHelper = try helper("new")
        let old = RelayInstaller(relayExecutable: oldHelper, claudePlugin: plugin,
                                 binDirectory: bin, codexHooksURL: hooks)
        let current = RelayInstaller(relayExecutable: newHelper, claudePlugin: plugin,
                                     binDirectory: bin, codexHooksURL: hooks)
        try old.install()
        try current.install()
        #expect(current.isInstalled)
        #expect(!old.isInstalled)
        for name in ["codex", "claude"] {
            #expect(FileManager.default.fileExists(
                atPath: bin.appendingPathComponent("\(name).vibecom-original").path))
        }
        let migratedHooks = try String(contentsOf: hooks, encoding: .utf8)
            .replacingOccurrences(of: "\\/", with: "/")
        #expect(migratedHooks.contains(newHelper.path))
        #expect(!migratedHooks.contains(oldHelper.path))
        #expect(migratedHooks.contains("keep-me"))

        try current.uninstall()
        for name in ["codex", "claude"] {
            let live = bin.appendingPathComponent(name)
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: live.path)
            #expect(destination == root.appendingPathComponent("original-\(name)").path)
        }
        let restoredHooks = try String(contentsOf: hooks, encoding: .utf8)
        #expect(restoredHooks.contains("keep-me"))
        #expect(!restoredHooks.contains("boundary codex"))
    }

    @Test("partial installation rolls back both commands")
    func installerRollback() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let helper = root.appendingPathComponent("VibecomRelay")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("helper".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        try Data("codex".utf8).write(to: bin.appendingPathComponent("codex"))

        let installer = RelayInstaller(
            relayExecutable: helper, claudePlugin: root,
            binDirectory: bin, codexHooksURL: root.appendingPathComponent("hooks.json"))
        #expect(throws: RelayInstallError.self) { try installer.install() }
        #expect(FileManager.default.fileExists(atPath: bin.appendingPathComponent("codex").path))
        #expect(!FileManager.default.fileExists(
            atPath: bin.appendingPathComponent("codex.vibecom-original").path))
    }

    @Test("a turn boundary resumes the same fake Codex conversation")
    func endToEndHandoff() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        let log = root.appendingPathComponent("launches.txt")
        let fake = root.appendingPathComponent("fake-codex")
        let relay = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/VibecomRelay")
        guard FileManager.default.isExecutableFile(atPath: relay.path) else { return }
        let shim = root.appendingPathComponent("codex")
        try FileManager.default.createSymbolicLink(at: shim, withDestinationURL: relay)
        let script = """
        #!/bin/sh
        if [ "$1" = "--help" ]; then
            printf '  --no-daemon\\n'
            exit 0
        fi
        printf '%s\\n' "$*" >> "$VIBECOM_TEST_LOG"
        trap 'exit 0' TERM
        while :; do sleep 0.05; done
        """
        try Data(script.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        let process = Process()
        process.executableURL = shim
        // Session managers such as Xirp resume an existing thread and append
        // the first prompt as a positional argument.
        process.arguments = [
            "-C", "/tmp/project", "resume", "old-thread", "--no-alt-screen",
            "do not replay me"
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["VIBECOM_RELAY_RUNTIME_DIR"] = runtime.path
        environment["VIBECOM_RELAY_ORIGINAL"] = fake.path
        environment["VIBECOM_TEST_LOG"] = log.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let relayPID = process.processIdentifier

        do {
            try await waitUntil {
                FileManager.default.fileExists(atPath: RelayPaths.session(relayPID, in: runtime).path)
                    && ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").count == 1
            }
            try RelayFiles.write(
                RelayCommand(accountKey: "next", label: "next@example.com"),
                to: RelayPaths.command(relayPID, in: runtime))
            #expect(kill(relayPID, SIGUSR1) == 0)

            let boundary = Process()
            boundary.executableURL = relay
            boundary.arguments = ["boundary", "codex", "idle"]
            var boundaryEnvironment = environment
            boundaryEnvironment["VIBECOM_RELAY_PID"] = String(relayPID)
            let child = try RelayFiles.read(
                RelaySession.self, from: RelayPaths.session(relayPID, in: runtime))
            boundaryEnvironment["VIBECOM_RELAY_CHILD_RUN_ID"] = try #require(child.childRunID).uuidString
            boundary.environment = boundaryEnvironment
            let input = Pipe()
            boundary.standardInput = input
            boundary.standardOutput = FileHandle.nullDevice
            boundary.standardError = FileHandle.nullDevice
            try boundary.run()
            input.fileHandleForWriting.write(Data("{\"session_id\":\"thread-42\"}".utf8))
            try input.fileHandleForWriting.close()
            boundary.waitUntilExit()

            try await waitUntil {
                ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                    .split(separator: "\n").count >= 2
            }
            let launches = try String(contentsOf: log, encoding: .utf8)
                .split(separator: "\n").map(String.init)
            #expect(launches[0].contains("do not replay me"))
            #expect(launches[0].hasPrefix("--no-daemon "))
            #expect(launches[1] == "--no-daemon -C /tmp/project resume thread-42 --no-alt-screen")
            #expect(!launches[1].contains("do not replay me"))

            try await waitUntil {
                guard let session = try? RelayFiles.read(
                    RelaySession.self, from: RelayPaths.session(relayPID, in: runtime))
                else { return false }
                return session.pendingAccountKey == nil && session.accountKey == "next"
            }
            // Codex may wait for input before emitting SessionStart for the
            // replacement. Queue another swap without delivering any hook.
            try RelayFiles.write(
                RelayCommand(accountKey: "third", label: "third@example.com"),
                to: RelayPaths.command(relayPID, in: runtime))
            #expect(kill(relayPID, SIGUSR1) == 0)
            try await waitUntil {
                guard let session = try? RelayFiles.read(
                    RelaySession.self, from: RelayPaths.session(relayPID, in: runtime))
                else { return false }
                let launchCount = ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                    .split(separator: "\n").count
                return session.pendingAccountKey == nil && session.accountKey == "third" && launchCount == 3
            }
            let repeatedLaunches = try String(contentsOf: log, encoding: .utf8)
                .split(separator: "\n").map(String.init)
            #expect(repeatedLaunches.count == 3)
            #expect(repeatedLaunches.last == "--no-daemon -C /tmp/project resume thread-42 --no-alt-screen")
        } catch {
            if let session = try? RelayFiles.read(
                RelaySession.self, from: RelayPaths.session(relayPID, in: runtime)),
                let child = session.childPID
            { _ = kill(child, SIGTERM) }
            _ = kill(relayPID, SIGTERM)
            throw error
        }

        if let session = try? RelayFiles.read(
            RelaySession.self, from: RelayPaths.session(relayPID, in: runtime)),
            let child = session.childPID
        { _ = kill(child, SIGTERM) }
        process.waitUntilExit()
    }

    @Test("moving a Claude session started with CLAUDE_CODE_OAUTH_TOKEN drops the token")
    func tokenSessionMovesOffTheToken() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        let log = root.appendingPathComponent("launches.txt")
        let fake = root.appendingPathComponent("fake-claude")
        let relay = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/VibecomRelay")
        guard FileManager.default.isExecutableFile(atPath: relay.path) else { return }
        let shim = root.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(at: shim, withDestinationURL: relay)
        let script = """
        #!/bin/sh
        printf 'token=%s\\n' "${CLAUDE_CODE_OAUTH_TOKEN:-none}" >> "$VIBECOM_TEST_LOG"
        trap 'exit 0' TERM
        while :; do sleep 0.05; done
        """
        try Data(script.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        let process = Process()
        process.executableURL = shim
        process.arguments = ["--resume", "old-session"]
        var environment = ProcessInfo.processInfo.environment
        environment["VIBECOM_RELAY_RUNTIME_DIR"] = runtime.path
        environment["VIBECOM_RELAY_ORIGINAL"] = fake.path
        environment["VIBECOM_TEST_LOG"] = log.path
        environment["CLAUDE_CODE_OAUTH_TOKEN"] = "test-token"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let relayPID = process.processIdentifier
        func lines() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func session() -> RelaySession? {
            try? RelayFiles.read(RelaySession.self, from: RelayPaths.session(relayPID, in: runtime))
        }
        defer {
            if let child = session()?.childPID { _ = kill(child, SIGTERM) }
            _ = kill(relayPID, SIGTERM)
            process.waitUntilExit()
        }

        try await waitUntil { session() != nil && lines().count == 1 }
        #expect(lines() == ["token=test-token"])
        #expect(session()?.usesTokenOverride == true)
        #expect(session()?.accountKey == nil)

        try RelayFiles.write(
            RelayCommand(accountKey: "next", label: "next@example.com"),
            to: RelayPaths.command(relayPID, in: runtime))
        #expect(kill(relayPID, SIGUSR1) == 0)
        let boundary = Process()
        boundary.executableURL = relay
        boundary.arguments = ["boundary", "claude", "idle"]
        var boundaryEnvironment = environment
        boundaryEnvironment["VIBECOM_RELAY_PID"] = String(relayPID)
        boundary.environment = boundaryEnvironment
        let input = Pipe()
        boundary.standardInput = input
        boundary.standardOutput = FileHandle.nullDevice
        boundary.standardError = FileHandle.nullDevice
        try boundary.run()
        input.fileHandleForWriting.write(Data("{\"session_id\":\"session-7\"}".utf8))
        try input.fileHandleForWriting.close()
        boundary.waitUntilExit()

        try await waitUntil { lines().count >= 2 && session()?.usesTokenOverride == false }
        #expect(lines()[1] == "token=none")
        #expect(session()?.accountKey == "next")
    }
}
