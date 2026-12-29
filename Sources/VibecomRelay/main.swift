import Darwin
import Foundation
import VibecomBarCore

private final class RelayRuntime: @unchecked Sendable {
    let provider: Provider
    let originalArguments: [String]
    let executable: URL
    let relayPID = getpid()
    var child: Process?
    var session = RelaySession(relayPID: getpid(), provider: .codex)
    var pending: RelayCommand?
    private var stopForCreditsWhenIdle = false
    var shouldResume = false
    private var lastActiveAt = Date()
    private var turnWatch: DispatchSourceTimer?
    private var observedCompletion: CodexTurnBoundary.Completion?
    private lazy var isolateCodex = provider == .codex
        && RelayArguments.isLocalCodexTUI(originalArguments)
        && (originalArguments.prefix(while: { $0 != "--" }).contains("--no-daemon")
            || Self.supportsCodexNoDaemon(executable))
    let claudePlugin: URL?
    /// Started with CLAUDE_CODE_OAUTH_TOKEN, so the child runs on that
    /// token's account rather than the Keychain login.
    let startedWithToken: Bool
    /// Set once Vibecom moves the session: from then on the child runs
    /// without the token, on the login Vibecom switched to.
    var dropsToken = false

    init(provider: Provider, arguments: [String], executable: URL, claudePlugin: URL?) {
        self.provider = provider
        self.originalArguments = arguments
        self.executable = executable
        self.claudePlugin = claudePlugin
        self.startedWithToken = provider == .claude
            && ProcessInfo.processInfo.environment[ClaudeTokenOverride.variable]?.isEmpty == false
        self.session = RelaySession(
            relayPID: relayPID, provider: provider,
            // The token's account is unknown; the Keychain login is not it.
            accountKey: startedWithToken ? nil : Self.currentAccountKey(provider: provider),
            sessionID: RelayArguments.sessionID(provider: provider, arguments: arguments),
            usesTokenOverride: startedWithToken)
        if provider == .claude { session.model = RelayArguments.claudeModel(arguments) }
    }

    private var runsOnToken: Bool { startedWithToken && !dropsToken }

    func start() throws {
        try RelayFiles.write(session, to: RelayPaths.session(relayPID))
        try launch(arguments: originalArguments)
    }

    func launch(arguments: [String]) throws {
        lastActiveAt = Date()
        let process = Process()
        process.executableURL = executable
        process.arguments = injected(arguments)
        var environment = ProcessInfo.processInfo.environment
        environment["VIBECOM_RELAY_PID"] = String(relayPID)
        if isolateCodex {
            let runID = UUID()
            session.childRunID = runID
            environment["VIBECOM_RELAY_CHILD_RUN_ID"] = runID.uuidString
            // Make the binding visible before the child can invoke a hook.
            try RelayFiles.write(session, to: RelayPaths.session(relayPID))
        } else {
            environment.removeValue(forKey: "VIBECOM_RELAY_CHILD_RUN_ID")
        }
        if dropsToken { environment.removeValue(forKey: ClaudeTokenOverride.variable) }
        process.environment = environment
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async { self?.childFinished(status: process.terminationStatus) }
        }
        child = process
        try process.run()
        // Foundation starts children in a new process group. In a terminal that
        // makes the child a background job, so its first stdin read gets SIGTTIN.
        // Give the child group the foreground terminal before allowing it to run.
        if isatty(STDIN_FILENO) == 1 {
            setTerminalForeground(process.processIdentifier)
            _ = kill(process.processIdentifier, SIGCONT)
        }
        session.childPID = process.processIdentifier
        session.accountKey = pending?.accountKey
            ?? (runsOnToken ? nil : Self.currentAccountKey(provider: provider))
        session.usesTokenOverride = runsOnToken
        session.updatedAt = Date()
        try RelayFiles.write(session, to: RelayPaths.session(relayPID))
    }

    private func injected(_ arguments: [String]) -> [String] {
        if isolateCodex && !arguments.prefix(while: { $0 != "--" }).contains("--no-daemon") {
            return ["--no-daemon"] + arguments
        }
        guard provider == .claude, let plugin = claudePlugin else { return arguments }
        return ["--plugin-dir", plugin.path] + arguments
    }

    private static func supportsCodexNoDaemon(_ executable: URL) -> Bool {
        let probe = Process()
        let output = Pipe()
        probe.executableURL = executable
        probe.arguments = ["--help"]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = output
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return false }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if probe.isRunning { probe.terminate() }
        }
        let help = output.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        return probe.terminationStatus == 0
            && String(decoding: help, as: UTF8.self)
                .split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "--no-daemon" }
    }

    func receivedSwapRequest() {
        // A scripted run exits after its turn; the next one uses the new login.
        guard !RelayArguments.isOneShot(provider: provider, arguments: originalArguments) else { return }
        if provider == .codex && !RelayArguments.isLocalCodexTUI(originalArguments) { return }
        guard let command = try? RelayFiles.read(
            RelayCommand.self, from: RelayPaths.command(relayPID))
        else { return }
        if command.stopForCredits == true {
            stopForCreditsWhenIdle = true
            session.pendingLabel = "credit protection"
            session.updatedAt = Date()
            try? RelayFiles.write(session, to: RelayPaths.session(relayPID))
            FileHandle.standardError.write(
                Data("\r\n\u{001B}[33mVibecom Relay:\u{001B}[0m credit protection will stop this Codex session after its current turn.\r\n".utf8))
            if session.isIdle { stopForCredits() }
            else { watchForCodexTurnCompletion() }
            return
        }
        pending = command
        session.pendingAccountKey = command.accountKey
        session.pendingLabel = command.label
        session.updatedAt = Date()
        try? RelayFiles.write(session, to: RelayPaths.session(relayPID))
        FileHandle.standardError.write(
            Data("\r\n\u{001B}[36mVibecom Relay:\u{001B}[0m switch to \(command.label) queued.\r\n".utf8))
        if session.isIdle { beginHandoff() }
        else { watchForCodexTurnCompletion() }
    }

    func receivedLifecycleEvent() {
        guard !shouldResume,
            let event = try? RelayFiles.read(RelayEvent.self, from: RelayPaths.event(relayPID)),
            event.childRunID == session.childRunID
        else { return }
        if let id = event.sessionID { session.sessionID = id }
        if let model = event.model { session.model = model }
        if event.lifecycle != .modelChanged { session.isIdle = event.lifecycle != .active }
        if event.lifecycle == .active {
            lastActiveAt = Date()
            observedCompletion = nil
        }
        session.updatedAt = Date()
        try? RelayFiles.write(session, to: RelayPaths.session(relayPID))
        if pending != nil, session.isIdle { beginHandoff() }
    }

    private func watchForCodexTurnCompletion() {
        guard provider == .codex, turnWatch == nil, let sessionID = session.sessionID else { return }
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let transcript = CodexTurnBoundary.transcript(for: sessionID, in: home) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, (self.pending != nil || self.stopForCreditsWhenIdle), !self.shouldResume,
                    self.session.sessionID == sessionID, self.turnWatch == nil
                else { return }
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + 2, repeating: .seconds(2))
                timer.setEventHandler { [weak self] in
                    guard let self, self.session.sessionID == sessionID else {
                        self?.stopWatchingCodexTurn()
                        return
                    }
                    let completion = CodexTurnBoundary.completion(in: transcript, after: self.lastActiveAt)
                    // Observe the same finished turn twice so ongoing writes
                    // or a newly submitted prompt can invalidate the boundary.
                    if let completion, completion == self.observedCompletion {
                        if self.stopForCreditsWhenIdle { self.stopForCredits() }
                        else { self.beginHandoff() }
                    } else {
                        self.observedCompletion = completion
                    }
                }
                self.turnWatch = timer
                timer.resume()
            }
        }
    }

    private func stopWatchingCodexTurn() {
        turnWatch?.cancel()
        turnWatch = nil
        observedCompletion = nil
    }

    private func beginHandoff() {
        guard !shouldResume, let child, child.isRunning, session.sessionID != nil else { return }
        stopWatchingCodexTurn()
        shouldResume = true
        session.isIdle = false
        try? RelayFiles.write(session, to: RelayPaths.session(relayPID))
        FileHandle.standardError.write(
            Data("\r\n\u{001B}[36mVibecom Relay:\u{001B}[0m moving this conversation…\r\n".utf8))
        child.terminate()
        let pid = child.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }

    private func stopForCredits() {
        guard !shouldResume, let child, child.isRunning else { return }
        stopForCreditsWhenIdle = false
        stopWatchingCodexTurn()
        session.pendingLabel = nil
        session.updatedAt = Date()
        try? RelayFiles.write(session, to: RelayPaths.session(relayPID))
        FileHandle.standardError.write(
            Data("\r\n\u{001B}[33mVibecom Relay:\u{001B}[0m Codex allowance is exhausted. Credit protection stopped this session. Resume it after the reset or switch accounts.\r\n".utf8))
        child.terminate()
        let pid = child.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }

    private func childFinished(status: Int32) {
        if isatty(STDIN_FILENO) == 1 { setTerminalForeground(relayPID) }
        guard shouldResume, let sessionID = session.sessionID else {
            cleanup()
            exit(status)
        }
        shouldResume = false
        // Moving the session means using the login Vibecom switched to; a
        // token left in the environment would keep it on the old account.
        dropsToken = true
        let arguments = RelayArguments.resume(
            provider: provider, sessionID: sessionID, original: originalArguments)
        do {
            // Codex resumes here without a prompt. Its SessionStart hook can
            // wait until the next prompt, so carry forward the idle boundary.
            if provider == .codex { session.isIdle = true }
            try launch(arguments: arguments)
            pending = nil
            session.pendingAccountKey = nil
            session.pendingLabel = nil
            session.updatedAt = Date()
            try? RelayFiles.write(session, to: RelayPaths.session(relayPID))
            FileHandle.standardError.write(
                Data("\r\n\u{001B}[32mVibecom Relay:\u{001B}[0m resumed on the new account.\r\n".utf8))
        } catch {
            FileHandle.standardError.write(
                Data("\r\nVibecom Relay could not resume: \(error.localizedDescription)\r\n".utf8))
            cleanup()
            exit(1)
        }
    }

    func cleanup() {
        stopWatchingCodexTurn()
        try? FileManager.default.removeItem(at: RelayPaths.session(relayPID))
        try? FileManager.default.removeItem(at: RelayPaths.command(relayPID))
        try? FileManager.default.removeItem(at: RelayPaths.event(relayPID))
    }

    private func setTerminalForeground(_ processGroup: pid_t) {
        var blocked = sigset_t()
        sigemptyset(&blocked)
        sigaddset(&blocked, SIGTTOU)
        var previous = sigset_t()
        sigprocmask(SIG_BLOCK, &blocked, &previous)
        _ = tcsetpgrp(STDIN_FILENO, processGroup)
        sigprocmask(SIG_SETMASK, &previous, nil)
    }

    private static func currentAccountKey(provider: Provider) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let url = provider == .codex
            ? home.appendingPathComponent(".codex/auth.json")
            : home.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if provider == .codex {
            return (root["tokens"] as? [String: Any])?["account_id"] as? String
        }
        let account = root["oauthAccount"] as? [String: Any]
        return account?["accountUuid"] as? String
            ?? (account?["emailAddress"] as? String)?.lowercased()
    }
}

private enum RelayMain {
    static func run() -> Never {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "install" { installerCommand(uninstall: false) }
        if arguments.first == "uninstall" { installerCommand(uninstall: true) }
        if arguments.first == "boundary" { boundary(Array(arguments.dropFirst())) }

        let name = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent.lowercased()
        let provider: Provider = name.contains("claude") ? .claude : .codex
        let original = ProcessInfo.processInfo.environment["VIBECOM_RELAY_ORIGINAL"]
            .map { URL(fileURLWithPath: $0) } ?? RelayPaths.originalExecutable(for: provider)
        guard FileManager.default.fileExists(atPath: original.path) else {
            fputs("Vibecom Relay: original \(provider.displayName) executable is missing.\n", stderr)
            exit(127)
        }

        let bundledPlugin = RelayPaths.claudePlugin(besides: RelayPaths.currentExecutable)
        let plugin = FileManager.default.fileExists(atPath: bundledPlugin.path) ? bundledPlugin : nil
        if provider == .claude, plugin == nil {
            fputs("Vibecom Relay: lifecycle plugin missing; this session can't move accounts.\n", stderr)
        }
        if provider == .claude,
            ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"]?.isEmpty == false
        {
            fputs(
                "Vibecom Relay: CLAUDE_CODE_OAUTH_TOKEN is set, so this session runs on that "
                    + "token's account. With auto swap on, Vibecom moves it to your active account "
                    + "after a turn. Remove the token from your shell profile, launchctl and tmux.\n",
                stderr)
        }
        let runtime = RelayRuntime(
            provider: provider, arguments: arguments,
            executable: RelayPaths.launchTarget(for: original), claudePlugin: plugin)
        signal(SIGUSR1, SIG_IGN)
        signal(SIGUSR2, SIG_IGN)
        let swap = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        swap.setEventHandler { runtime.receivedSwapRequest() }
        swap.resume()
        let lifecycle = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        lifecycle.setEventHandler { runtime.receivedLifecycleEvent() }
        lifecycle.resume()

        do { try runtime.start() } catch {
            fputs("Vibecom Relay: \(error.localizedDescription)\n", stderr)
            runtime.cleanup()
            exit(1)
        }
        dispatchMain()
    }

    private static func installerCommand(uninstall: Bool) -> Never {
        let helper = RelayPaths.currentExecutable
        let installer = RelayInstaller(
            relayExecutable: helper, claudePlugin: RelayPaths.claudePlugin(besides: helper))
        do {
            if uninstall {
                try installer.uninstall()
                print("Vibecom Relay: uninstalled")
            } else {
                try installer.install()
                print("Vibecom Relay: installed")
            }
            exit(0)
        } catch {
            fputs("Vibecom Relay: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func boundary(_ arguments: [String]) -> Never {
        let environment = ProcessInfo.processInfo.environment
        let inheritedPID = environment["VIBECOM_RELAY_PID"].flatMap(Int32.init)
        let childRunID = environment["VIBECOM_RELAY_CHILD_RUN_ID"].flatMap(UUID.init(uuidString:))
        let lifecycle = RelayLifecycleEvent(rawValue: arguments.last ?? "idle") ?? .idle
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let json = (try? JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:]
        let sessionID = json["session_id"] as? String ?? json["thread_id"] as? String
            ?? json["thread-id"] as? String
        let pid: Int32
        let binding: UUID?
        if arguments.first == "codex" {
            guard let recipient = RelayController().codexHookRecipient(
                inheritedPID: inheritedPID, childRunID: childRunID, sessionID: sessionID)
            else { exit(0) }
            pid = recipient.relayPID
            binding = recipient.childRunID
        } else {
            guard let inheritedPID, inheritedPID > 1, kill(inheritedPID, 0) == 0 else { exit(0) }
            pid = inheritedPID
            binding = nil
        }
        guard (try? RelayFiles.write(
            RelayEvent(lifecycle: lifecycle, sessionID: sessionID, childRunID: binding,
                       model: json["to_model"] as? String ?? json["model"] as? String),
            to: RelayPaths.event(pid))) != nil else { exit(0) }
        _ = kill(pid, SIGUSR2)
        exit(0)
    }
}

RelayMain.run()
