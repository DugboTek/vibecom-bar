import Darwin
import Foundation

public struct RelaySession: Codable, Equatable, Sendable, Identifiable {
    public var id: Int32 { relayPID }
    public let relayPID: Int32
    public var childPID: Int32?
    public var childRunID: UUID?
    public let provider: Provider
    public var accountKey: String?
    public var sessionID: String?
    public var model: String?
    public var isIdle: Bool
    public var pendingAccountKey: String?
    public var pendingLabel: String?
    public var updatedAt: Date
    /// True while the session runs on CLAUDE_CODE_OAUTH_TOKEN instead of the
    /// Keychain login; its account is then unknown. The relay drops the token
    /// when it moves the session. Nil from relays that predate this field,
    /// which cannot drop it.
    public var usesTokenOverride: Bool?

    public init(
        relayPID: Int32, childPID: Int32? = nil, provider: Provider,
        accountKey: String? = nil, sessionID: String? = nil, isIdle: Bool = false,
        pendingAccountKey: String? = nil, pendingLabel: String? = nil,
        updatedAt: Date = Date(), usesTokenOverride: Bool? = nil
    ) {
        self.relayPID = relayPID
        self.childPID = childPID
        self.provider = provider
        self.accountKey = accountKey
        self.sessionID = sessionID
        self.isIdle = isIdle
        self.pendingAccountKey = pendingAccountKey
        self.pendingLabel = pendingLabel
        self.updatedAt = updatedAt
        self.usesTokenOverride = usesTokenOverride
    }
}

public struct RelayCommand: Codable, Equatable, Sendable {
    public let accountKey: String?
    public let label: String
    public let stopForCredits: Bool?

    public init(accountKey: String?, label: String, stopForCredits: Bool = false) {
        self.accountKey = accountKey
        self.label = label
        self.stopForCredits = stopForCredits
    }
}

public enum RelayLifecycleEvent: String, Codable, Sendable {
    case started
    case active
    case idle
    case modelChanged
}

public struct RelayEvent: Codable, Equatable, Sendable {
    public let lifecycle: RelayLifecycleEvent
    public let sessionID: String?
    public let childRunID: UUID?

    public let model: String?

    public init(lifecycle: RelayLifecycleEvent, sessionID: String?, childRunID: UUID? = nil, model: String? = nil) {
        self.model = model
        self.lifecycle = lifecycle
        self.sessionID = sessionID
        self.childRunID = childRunID
    }
}

public enum RelayPaths {
    public static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibecomBar", isDirectory: true)
    }

    public static var runtimeDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["VIBECOM_RELAY_RUNTIME_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return supportDirectory.appendingPathComponent("relay", isDirectory: true)
    }

    public static func session(_ pid: Int32, in directory: URL = runtimeDirectory) -> URL {
        directory.appendingPathComponent("\(pid).json")
    }

    public static func command(_ pid: Int32, in directory: URL = runtimeDirectory) -> URL {
        directory.appendingPathComponent("\(pid).command.json")
    }

    public static func event(_ pid: Int32, in directory: URL = runtimeDirectory) -> URL {
        directory.appendingPathComponent("\(pid).event.json")
    }

    public static func executable(for provider: Provider) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/\(provider == .codex ? "codex" : "claude")")
    }

    public static func originalExecutable(for provider: Provider) -> URL {
        executable(for: provider).appendingPathExtension("vibecom-original")
    }

    /// The CLI a relay should start. Claude Code's installer keeps each
    /// version in `~/.local/share/claude/versions/<semver>` and normally
    /// repoints `~/.local/bin/claude` at the newest one. With the relay in that
    /// spot, the saved original link stayed on the version current at install
    /// time, so every relay session ran a month-old Claude Code. When the
    /// original points into such a versions folder, the newest version wins.
    public static func launchTarget(for original: URL) -> URL {
        let manager = FileManager.default
        let resolved = original.resolvingSymlinksInPath()
        let folder = resolved.deletingLastPathComponent()
        guard folder.lastPathComponent == "versions",
            let current = Version(resolved.lastPathComponent),
            let names = try? manager.contentsOfDirectory(atPath: folder.path)
        else { return original }
        let newest = names
            .compactMap { name in Version(name).map { (name, $0) } }
            .filter { manager.isExecutableFile(atPath: folder.appendingPathComponent($0.0).path) }
            .max { $0.1 < $1.1 }
        guard let newest, current < newest.1 else { return original }
        return folder.appendingPathComponent(newest.0)
    }

    struct Version: Comparable {
        let parts: [Int]
        init?(_ text: String) {
            let pieces = text.split(separator: ".")
            guard pieces.count >= 2 else { return nil }
            var parts: [Int] = []
            for piece in pieces {
                guard let number = Int(piece) else { return nil }
                parts.append(number)
            }
            self.parts = parts
        }
        static func < (lhs: Version, rhs: Version) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    }

    /// This process's own executable, symlinks resolved. `argv[0]` is only
    /// `claude` when the command is found on PATH, which made the relay look
    /// for its Claude plugin relative to the working directory and silently
    /// start sessions without the hooks that report idle turns.
    public static var currentExecutable: URL {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        if length > 0 {
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).resolvingSymlinksInPath()
        }
        return (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
    }

    public static func claudePlugin(besides helper: URL) -> URL {
        helper.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/VibecomRelayClaudePlugin", isDirectory: true)
    }
}

public enum RelayFiles {
    public static func prepareRuntimeDirectory(_ directory: URL = RelayPaths.runtimeDirectory) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try prepareRuntimeDirectory(url.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(contentsOf: url))
    }
}

public enum RelayArguments {
    public static func claudeModel(_ arguments: [String]) -> String? {
        let options = arguments.prefix { $0 != "--" }
        for index in options.indices.reversed() {
            let argument = options[index]
            if argument.hasPrefix("--model=") { return String(argument.dropFirst("--model=".count)) }
            if argument == "--model", options.indices.contains(index + 1) {
                let value = options[index + 1]
                if !value.hasPrefix("-") { return value }
            }
        }
        return nil
    }
    public static func isLocalCodexTUI(_ arguments: [String]) -> Bool {
        let utilityCommands: Set<String> = [
            "agents", "exec", "e", "review", "login", "logout", "mcp", "plugin",
            "app-server", "remote-control", "app", "completion", "update", "doctor",
            "sandbox", "debug", "queue", "archive", "delete", "migrate-rollouts",
            "migrate-nfs-db", "unarchive", "exec-server", "features", "help",
        ]
        let valued: Set<String> = [
            "-c", "--config", "-m", "--model", "-p", "--profile", "-s", "--sandbox",
            "-C", "--cd", "--add-dir", "-a", "--ask-for-approval", "-i", "--image",
            "--enable", "--disable", "--local-provider",
        ]
        var index = 0
        var isCommandPosition = true
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" { break }
            if ["--remote", "--help", "-h", "--version", "-V"].contains(argument)
                || argument.hasPrefix("--remote=") { return false }
            if isCommandPosition && !argument.hasPrefix("-") {
                if utilityCommands.contains(argument) { return false }
                isCommandPosition = false
            }
            index += valued.contains(argument) ? 2 : 1
        }
        return true
    }

    /// The conversation a launch names up front. Xirp starts every Claude
    /// session with `--session-id`, so the relay knows what to resume before
    /// any hook has reported in.
    public static func sessionID(provider: Provider, arguments: [String]) -> String? {
        let flags: Set<String> = provider == .claude ? ["--session-id", "--resume", "-r"] : ["resume"]
        for (index, argument) in arguments.enumerated() where flags.contains(argument) {
            let next = index + 1 < arguments.count ? arguments[index + 1] : nil
            if let next, !next.hasPrefix("-"), !next.isEmpty { return next }
        }
        if provider == .claude,
            let inline = arguments.first(where: { $0.hasPrefix("--session-id=") || $0.hasPrefix("--resume=") })
        {
            let value = String(inline.split(separator: "=", maxSplits: 1).last ?? "")
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// A non-interactive run (`codex exec`, `claude -p`) answers one prompt
    /// and exits, and its next run starts on whatever login is current. It
    /// must never be handed off: resuming it would turn a scripted job into an
    /// interactive session with no terminal.
    public static func isOneShot(provider: Provider, arguments: [String]) -> Bool {
        switch provider {
        case .claude:
            return arguments.contains { $0 == "-p" || $0 == "--print" || $0.hasPrefix("--print=") }
        case .codex:
            let valued: Set<String> = ["-c", "--config", "-m", "--model", "-p", "--profile", "-s",
                "--sandbox", "-C", "--cd", "--add-dir", "-a", "--ask-for-approval", "-i", "--image",
                "--enable", "--disable", "--local-provider"]
            var index = 0
            while index < arguments.count {
                let argument = arguments[index]
                if argument == "--" { return false }
                if argument.hasPrefix("-") {
                    index += valued.contains(argument) ? 2 : 1
                    continue
                }
                return argument == "exec" || argument == "e"
            }
            return false
        }
    }

    public static func resume(
        provider: Provider, sessionID: String, original: [String]
    ) -> [String] {
        switch provider {
        case .codex:
            return codexResume(sessionID: sessionID, original: original)
        case .claude:
            return claudeResume(sessionID: sessionID, original: original)
        }
    }

    private static func codexResume(sessionID: String, original: [String]) -> [String] {
        if let index = original.firstIndex(of: "resume") {
            let before = optionsOnly(Array(original[..<index]), provider: .codex)
            let resumeArguments = Array(original[(index + 1)...])
            let after = resumeArguments.first?.hasPrefix("-") == false
                ? Array(resumeArguments.dropFirst()) : resumeArguments
            return before + ["resume", sessionID] + optionsOnly(after, provider: .codex)
        }
        return ["resume", sessionID] + optionsOnly(original, provider: .codex)
    }

    private static func claudeResume(sessionID: String, original: [String]) -> [String] {
        if let index = original.firstIndex(where: { $0 == "--resume" || $0 == "-r" }) {
            let before = optionsOnly(Array(original[..<index]), provider: .claude)
            let resumeArguments = Array(original[(index + 1)...])
            let after = resumeArguments.first?.hasPrefix("-") == false
                ? Array(resumeArguments.dropFirst()) : resumeArguments
            return before + ["--resume", sessionID] + optionsOnly(after, provider: .claude)
        }
        return ["--resume", sessionID] + optionsOnly(original, provider: .claude)
    }

    /// A first-launch prompt must not be replayed when the same conversation is resumed.
    /// Preserve flags and their values, while dropping positional prompt text.
    private static func optionsOnly(_ arguments: [String], provider: Provider) -> [String] {
        let valued: Set<String> = provider == .codex
            ? ["-c", "--config", "-m", "--model", "-p", "--profile", "-s", "--sandbox",
               "-C", "--cd", "--add-dir", "-a", "--ask-for-approval", "-i", "--image"]
            : ["--add-dir", "--agent", "--agents", "--allowedTools", "--allowed-tools",
               "--append-system-prompt", "--autocompact", "--betas", "--debug", "--debug-file",
               "--disallowedTools", "--disallowed-tools", "--effort", "--fallback-model", "--file",
               "--mcp-config", "--model", "--name", "--permission-mode", "--plugin-dir",
               "--setting-sources", "--settings", "--system-prompt"]
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("-") else {
                index += 1
                continue
            }
            result.append(argument)
            if valued.contains(argument), index + 1 < arguments.count {
                result.append(arguments[index + 1])
                index += 1
            }
            index += 1
        }
        return result
    }
}

public struct RelayController: @unchecked Sendable {
    private let runtimeDirectory: URL
    private let signal: @Sendable (Int32, Int32) -> Int32
    private let isRelayProcess: @Sendable (Int32) -> Bool
    private let processArguments: @Sendable (Int32) -> [String]?
    private let processHasTokenOverride: @Sendable (Int32) -> Bool

    public init(
        runtimeDirectory: URL = RelayPaths.runtimeDirectory,
        signal: @escaping @Sendable (Int32, Int32) -> Int32 = { kill($0, $1) },
        isRelayProcess: @escaping @Sendable (Int32) -> Bool = Self.processIsRelay,
        processArguments: @escaping @Sendable (Int32) -> [String]? = Self.processArguments,
        processHasTokenOverride: @escaping @Sendable (Int32) -> Bool = {
            Self.processEnvironmentNames($0)?.contains(ClaudeTokenOverride.variable) == true
        }
    ) {
        self.runtimeDirectory = runtimeDirectory
        self.signal = signal
        self.isRelayProcess = isRelayProcess
        self.processArguments = processArguments
        self.processHasTokenOverride = processHasTokenOverride
    }

    /// Claude sessions running on CLAUDE_CODE_OAUTH_TOKEN. Switching the
    /// Keychain login never reaches them. `movable` ones run under a relay
    /// that drops the token when it moves the session; `stranded` ones run
    /// under an older relay that cannot, so only a restart in a shell without
    /// the token moves them.
    public func tokenOverrideSessions() -> (movable: Int, stranded: Int) {
        var movable = 0
        var stranded = 0
        for (_, session) in liveSessions() where hasTokenOverride(session) {
            if session.usesTokenOverride == true { movable += 1 } else { stranded += 1 }
        }
        return (movable, stranded)
    }

    /// Moves Claude sessions that run on CLAUDE_CODE_OAUTH_TOKEN to `to` after
    /// their current turn. Their account is unknown, so this is the only way
    /// account switching can reach them.
    @discardableResult
    public func queueTokenHandoff(to: StoredAccount, matching: (RelaySession) -> Bool = { _ in true }) -> Int {
        guard to.provider == .claude else { return 0 }
        let targetKey = Self.accountKey(for: to)
        var count = 0
        for (url, session) in liveSessions() where session.usesTokenOverride == true && matching(session) {
            guard hasTokenOverride(session), !isOneShotSession(session) else { continue }
            if targetKey != nil, session.pendingAccountKey == targetKey { continue }
            if send(to: to, key: targetKey, session: session, url: url) { count += 1 }
        }
        return count
    }

    /// Whether the session's Claude process runs on the token. The child is
    /// checked, not the relay: a relay that moved its session keeps the
    /// variable itself but no longer passes it on.
    func hasTokenOverride(_ session: RelaySession) -> Bool {
        guard session.provider == .claude else { return false }
        if session.usesTokenOverride == false { return false }
        return processHasTokenOverride(session.childPID ?? session.relayPID)
    }

    /// Live relay sessions. A relay that is gone, or whose PID now belongs to
    /// something else, leaves its files behind; clearing them keeps scans small.
    private func liveSessions() -> [(URL, RelaySession)] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: runtimeDirectory, includingPropertiesForKeys: nil)
        else { return [] }
        var result: [(URL, RelaySession)] = []
        for url in entries where Self.sessionPID(from: url) != nil {
            guard let session = try? RelayFiles.read(RelaySession.self, from: url) else { continue }
            guard signal(session.relayPID, 0) == 0, isRelayProcess(session.relayPID) else {
                for stale in [url, RelayPaths.command(session.relayPID, in: runtimeDirectory),
                              RelayPaths.event(session.relayPID, in: runtimeDirectory)] {
                    try? FileManager.default.removeItem(at: stale)
                }
                continue
            }
            result.append((url, session))
        }
        return result
    }

    private func send(to: StoredAccount, key: String?, session: RelaySession, url: URL) -> Bool {
        var session = session
        let command = RelayCommand(accountKey: key, label: to.label)
        guard (try? RelayFiles.write(
            command, to: RelayPaths.command(session.relayPID, in: runtimeDirectory))) != nil else {
            return false
        }
        session.pendingAccountKey = key
        session.pendingLabel = to.label
        session.updatedAt = Date()
        try? RelayFiles.write(session, to: url)
        return signal(session.relayPID, SIGUSR1) == 0
    }

    @discardableResult
    public func queueHandoff(from: StoredAccount?, to: StoredAccount, matching: (RelaySession) -> Bool = { _ in true }) -> Int {
        let sourceKey = Self.accountKey(for: from)
        let targetKey = Self.accountKey(for: to)
        var count = 0
        for (url, session) in liveSessions() {
            guard session.provider == to.provider, matching(session),
                sourceKey == nil || session.accountKey == sourceKey
            else { continue }
            // Scripted runs finish and exit on their own; see isOneShot.
            if isOneShotSession(session) { continue }
            // A token session's account is unknown (older relays recorded the
            // Keychain login instead); queueTokenHandoff handles those.
            if hasTokenOverride(session) { continue }
            // Already there, or already asked: asking again on every refresh
            // would print "switch queued" into the session each time.
            if targetKey != nil, session.accountKey == targetKey { continue }
            if targetKey != nil, session.pendingAccountKey == targetKey { continue }
            if send(to: to, key: targetKey, session: session, url: url) { count += 1 }
        }
        return count
    }

    /// Stops relayed interactive Codex sessions at their next completed turn.
    /// Sessions with a handoff already queued are left alone so they can move
    /// to the account with remaining allowance.
    @discardableResult
    public func queueCreditBlock(for account: StoredAccount) -> Int {
        guard account.provider == .codex, let key = Self.accountKey(for: account) else { return 0 }
        var count = 0
        for (url, session) in liveSessions() {
            guard session.provider == .codex, session.accountKey == key,
                session.pendingAccountKey == nil
            else { continue }
            if isOneShotSession(session) { continue }
            if let existing = try? RelayFiles.read(RelayCommand.self, from: RelayPaths.command(
                session.relayPID, in: runtimeDirectory)), existing.stopForCredits == true {
                continue
            }
            let command = RelayCommand(
                accountKey: nil, label: "credit protection", stopForCredits: true)
            guard (try? RelayFiles.write(
                command, to: RelayPaths.command(session.relayPID, in: runtimeDirectory))) != nil
            else { continue }
            var updated = session
            updated.pendingLabel = "credit protection"
            updated.updatedAt = Date()
            try? RelayFiles.write(updated, to: url)
            if signal(session.relayPID, SIGUSR1) == 0 { count += 1 }
        }
        return count
    }

    /// Shared daemon hooks can carry a PID that belongs to an earlier relay.
    /// Route by exact thread only when a single legacy relay owns it.
    public func codexHookRecipient(
        inheritedPID: Int32?, childRunID: UUID?, sessionID: String?
    ) -> RelaySession? {
        if let inheritedPID, inheritedPID > 1, isRelayProcess(inheritedPID),
            let session = try? RelayFiles.read(
                RelaySession.self, from: RelayPaths.session(inheritedPID, in: runtimeDirectory)),
            session.relayPID == inheritedPID, session.provider == .codex
        {
            if let childRunID, session.childRunID == childRunID { return session }
            if childRunID == nil, session.childRunID == nil,
                session.sessionID == nil || sessionID == nil
            { return session }
        }
        guard let sessionID, !sessionID.isEmpty else { return nil }
        let matches = liveSessions().map(\.1).filter {
            $0.provider == .codex && $0.sessionID == sessionID && $0.childPID != nil
        }
        guard matches.count == 1, let session = matches.first, session.childRunID == nil
        else { return nil }
        return session
    }

    public func latestClaudeModel(for account: StoredAccount) -> String? {
        guard let key = Self.accountKey(for: account) else { return nil }
        var latest: RelaySession?
        for (_, session) in liveSessions() where session.provider == .claude && session.accountKey == key {
            if session.model != nil && session.updatedAt > (latest?.updatedAt ?? .distantPast) {
                latest = session
            }
        }
        return latest?.model
    }

    private static func sessionPID(from url: URL) -> Int32? {
        guard url.pathExtension == "json" else { return nil }
        return Int32(url.deletingPathExtension().lastPathComponent)
    }

    /// Read from the live process, so relays started by older builds, which
    /// do not record it, are covered too.
    func isOneShotSession(_ session: RelaySession) -> Bool {
        for pid in [session.childPID, session.relayPID].compactMap({ $0 }) {
            guard let arguments = processArguments(pid), !arguments.isEmpty else { continue }
            let cliArguments = Array(arguments.dropFirst())
            return session.provider == .codex
                ? !RelayArguments.isLocalCodexTUI(cliArguments)
                : RelayArguments.isOneShot(provider: session.provider, arguments: cliArguments)
        }
        return false
    }

    /// A process's argv, from the kernel. Nil when it cannot be read.
    public static func processArguments(_ pid: Int32) -> [String]? {
        processArgumentsAndEnvironment(pid)?.arguments
    }

    /// The names of a process's environment variables, never their values.
    /// Nil when it cannot be read (another user's process, or gone).
    public static func processEnvironmentNames(_ pid: Int32) -> Set<String>? {
        guard let environment = processArgumentsAndEnvironment(pid)?.environment else { return nil }
        return Set(environment.compactMap { entry in
            entry.firstIndex(of: "=").map { String(entry[..<$0]) }
        })
    }

    private static func processArgumentsAndEnvironment(_ pid: Int32)
        -> (arguments: [String], environment: [String])?
    {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseProcArgs(Array(buffer.prefix(size)))
    }

    /// KERN_PROCARGS2 layout: argc, the executable path, padding, then argc
    /// argument strings followed by the environment, each NUL-terminated and
    /// ending at an empty string.
    static func parseProcArgs(_ buffer: [UInt8]) -> (arguments: [String], environment: [String])? {
        let size = buffer.count
        guard size > MemoryLayout<Int32>.size else { return nil }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var index = MemoryLayout<Int32>.size
        // Skip the executable path and the padding after it.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var strings: [String] = []
        while index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            if index == start, strings.count >= count { break }
            strings.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        let arguments = Array(strings.prefix(count))
        let environment = Array(strings.dropFirst(count)).filter { $0.contains("=") }
        return (arguments, environment)
    }

    public static func processIsRelay(_ pid: Int32) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return false }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self))
            .lastPathComponent == "VibecomRelay"
    }

    public static func accountKey(for account: StoredAccount?) -> String? {
        guard let account else { return nil }
        return account.identity.accountUUID ?? account.identity.email?.lowercased()
    }
}

public enum RelayInstallError: LocalizedError {
    case relayMissing
    case pluginMissing
    case cliMissing(String)
    case unexpectedExistingBackup(String)
    case originalMissing(String)
    case invalidHooks

    public var errorDescription: String? {
        switch self {
        case .relayMissing: "The Vibecom Relay helper is missing from this app."
        case .pluginMissing: "The Claude lifecycle plugin is missing from this app."
        case .cliMissing(let name): "The \(name) CLI was not found in ~/.local/bin."
        case .unexpectedExistingBackup(let name):
            "A \(name).vibecom-original backup already exists and was left untouched."
        case .originalMissing(let name):
            "The original \(name) command is missing, so the relay was left in place."
        case .invalidHooks: "The existing Codex hooks file isn't valid JSON, so it was left untouched."
        }
    }
}

public struct RelayInstaller: Sendable {
    private enum PreviousInstall {
        case originalCommand
        case relayLink(URL)
    }

    public let relayExecutable: URL
    public let claudePlugin: URL
    public let binDirectory: URL
    public let codexHooksURL: URL

    public init(
        relayExecutable: URL,
        claudePlugin: URL,
        binDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin", isDirectory: true),
        codexHooksURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/hooks.json")
    ) {
        self.relayExecutable = relayExecutable
        self.claudePlugin = claudePlugin
        self.binDirectory = binDirectory
        self.codexHooksURL = codexHooksURL
    }

    public var isInstalled: Bool { Provider.allCases.allSatisfy(isInstalled) }

    public func isInstalled(_ provider: Provider) -> Bool {
        let path = executable(for: provider)
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path.path)
        else { return false }
        return resolvedLink(destination, relativeTo: path) == relayExecutable.standardizedFileURL
    }

    /// Providers whose command no longer goes through the relay although a
    /// relay install left its backup behind: the CLI's own updater rewrote the
    /// link. Codex did this on Oct 19, which used to switch the relay off for
    /// Claude too.
    public var providersNeedingRepair: [Provider] {
        Provider.allCases.filter { provider in
            !isInstalled(provider)
                && FileManager.default.fileExists(atPath: originalExecutable(for: provider).path)
        }
    }

    public func install() throws {
        guard FileManager.default.isExecutableFile(atPath: relayExecutable.path) else {
            throw RelayInstallError.relayMissing
        }
        guard FileManager.default.fileExists(atPath: claudePlugin.path) else {
            throw RelayInstallError.pluginMissing
        }
        let hooksExisted = FileManager.default.fileExists(atPath: codexHooksURL.path)
        let previousHooks = hooksExisted ? try Data(contentsOf: codexHooksURL) : nil
        var installed: [(Provider, PreviousInstall)] = []
        do {
            for provider in Provider.allCases {
                if let previous = try install(provider) { installed.append((provider, previous)) }
            }
            try installCodexHooks()
        } catch {
            for (provider, previous) in installed.reversed() {
                switch previous {
                case .originalCommand: try? restore(provider)
                case .relayLink(let destination): try? link(provider, to: destination)
                }
            }
            if let previousHooks {
                try? previousHooks.write(to: codexHooksURL, options: [.atomic])
            } else if !hooksExisted {
                try? FileManager.default.removeItem(at: codexHooksURL)
            }
            throw error
        }
    }

    public func uninstall() throws {
        for provider in Provider.allCases {
            let live = executable(for: provider)
            let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: live.path)
            let isCurrent = destination.map {
                resolvedLink($0, relativeTo: live) == relayExecutable.standardizedFileURL
            } ?? false
            guard isCurrent || previousRelay(for: provider) != nil else { continue }
            try restore(provider)
        }
        try uninstallCodexHooks()
    }

    @discardableResult
    private func install(_ provider: Provider) throws -> PreviousInstall? {
        let live = executable(for: provider)
        let backup = originalExecutable(for: provider)
        let manager = FileManager.default
        try manager.createDirectory(
            at: live.deletingLastPathComponent(), withIntermediateDirectories: true)

        if let destination = try? manager.destinationOfSymbolicLink(atPath: live.path),
            resolvedLink(destination, relativeTo: live) == relayExecutable.standardizedFileURL
        { return nil }
        if let previous = previousRelay(for: provider) {
            try link(provider, to: relayExecutable)
            return .relayLink(previous)
        }
        guard manager.fileExists(atPath: live.path) else {
            throw RelayInstallError.cliMissing(provider == .codex ? "Codex" : "Claude")
        }
        if (try? manager.destinationOfSymbolicLink(atPath: backup.path)) != nil
            || manager.fileExists(atPath: backup.path)
        {
            // The CLI's updater replaced the relay link with its own, newer
            // command. That command becomes the original; the old backup is
            // kept beside it rather than deleted.
            let previous = backup.appendingPathExtension("previous")
            try? manager.removeItem(at: previous)
            try manager.moveItem(at: backup, to: previous)
        }
        try manager.moveItem(at: live, to: backup)
        do {
            try manager.createSymbolicLink(at: live, withDestinationURL: relayExecutable)
        } catch {
            try? manager.moveItem(at: backup, to: live)
            throw error
        }
        return .originalCommand
    }

    private func previousRelay(for provider: Provider) -> URL? {
        let live = executable(for: provider)
        guard FileManager.default.fileExists(atPath: originalExecutable(for: provider).path),
            let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: live.path)
        else { return nil }
        let target = resolvedLink(destination, relativeTo: live)
        let contents = target.deletingLastPathComponent().deletingLastPathComponent()
        guard target.lastPathComponent == "VibecomRelay",
            target.deletingLastPathComponent().lastPathComponent == "MacOS",
            contents.lastPathComponent == "Contents",
            contents.deletingLastPathComponent().lastPathComponent == "Vibecom Bar.app"
        else { return nil }
        return target
    }

    private func link(_ provider: Provider, to target: URL) throws {
        let live = executable(for: provider)
        let replacement = live.deletingLastPathComponent()
            .appendingPathComponent(".\(live.lastPathComponent).vibecom-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: replacement, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: replacement) }
        guard rename(replacement.path, live.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func restore(_ provider: Provider) throws {
        let manager = FileManager.default
        let live = executable(for: provider)
        let backup = originalExecutable(for: provider)
        guard manager.fileExists(atPath: backup.path) else {
            throw RelayInstallError.originalMissing(provider == .codex ? "Codex" : "Claude")
        }
        if manager.fileExists(atPath: live.path) { try manager.removeItem(at: live) }
        try manager.moveItem(at: backup, to: live)
    }

    private func executable(for provider: Provider) -> URL {
        binDirectory.appendingPathComponent(provider == .codex ? "codex" : "claude")
    }

    private func originalExecutable(for provider: Provider) -> URL {
        executable(for: provider).appendingPathExtension("vibecom-original")
    }

    private func resolvedLink(_ destination: String, relativeTo link: URL) -> URL {
        let url = URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent())
        return url.standardizedFileURL
    }

    private var hookMarker: String { " boundary codex " }

    private func hook(_ lifecycle: String) -> [String: Any] {
        let command = "\"\(relayExecutable.path.replacingOccurrences(of: "\"", with: "\\\""))\" boundary codex \(lifecycle)"
        return ["hooks": [["type": "command", "command": command, "timeout": 5]]]
    }

    private func installCodexHooks() throws {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: codexHooksURL.path) {
            let object = try? JSONSerialization.jsonObject(with: Data(contentsOf: codexHooksURL))
            guard let existing = object as? [String: Any] else { throw RelayInstallError.invalidHooks }
            root = existing
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, lifecycle) in [
            ("SessionStart", "started"), ("UserPromptSubmit", "active"),
            ("Stop", "idle"), ("Interrupt", "idle"), ("SessionEnd", "idle"),
        ] {
            var handlers = removingOurHooks(from: hooks[event] as? [[String: Any]] ?? [])
            handlers.append(hook(lifecycle))
            hooks[event] = handlers
        }
        root["hooks"] = hooks
        try writeJSON(root, to: codexHooksURL)
    }

    private func uninstallCodexHooks() throws {
        guard FileManager.default.fileExists(atPath: codexHooksURL.path),
            let rootObject = try? JSONSerialization.jsonObject(with: Data(contentsOf: codexHooksURL)),
            var root = rootObject as? [String: Any], var hooks = root["hooks"] as? [String: Any]
        else { return }
        for (event, value) in hooks {
            guard let handlers = value as? [[String: Any]] else { continue }
            let filtered = removingOurHooks(from: handlers)
            if filtered.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = filtered }
        }
        root["hooks"] = hooks
        try writeJSON(root, to: codexHooksURL)
    }

    private func removingOurHooks(from handlers: [[String: Any]]) -> [[String: Any]] {
        handlers.compactMap { handler in
            guard let commands = handler["hooks"] as? [[String: Any]] else { return handler }
            let remaining = commands.filter {
                ($0["command"] as? String)?.contains(hookMarker) != true
            }
            guard !remaining.isEmpty else { return nil }
            var updated = handler
            updated["hooks"] = remaining
            return updated
        }
    }

    private func writeJSON(_ object: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Where `CLAUDE_CODE_OAUTH_TOKEN` is being set. Claude Code prefers that
/// variable over its Keychain login, so every session started with it stays on
/// the token's account no matter what vibecom bar switches to.
public enum ClaudeTokenOverride {
    public static let variable = "CLAUDE_CODE_OAUTH_TOKEN"
    static let profiles = [".zshenv", ".zprofile", ".zshrc", ".zlogin", ".bash_profile", ".bashrc", ".profile"]

    public static func sources(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        tmuxHasIt: () -> Bool = tmuxGlobalEnvironmentHasToken
    ) -> [String] {
        var found: [String] = []
        if environment[variable]?.isEmpty == false {
            found.append("the login session (launchctl), so apps opened from the Dock inherit it")
        }
        if tmuxHasIt() {
            found.append("the tmux server's environment, so every new tmux window inherits it")
        }
        for name in profiles {
            guard let text = try? String(contentsOf: home.appendingPathComponent(name), encoding: .utf8)
            else { continue }
            let setsIt = text.split(separator: "\n").contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.hasPrefix("#") && trimmed.contains("\(variable)=")
                    && (trimmed.hasPrefix("export") || trimmed.hasPrefix(variable)
                        || trimmed.hasPrefix("launchctl"))
            }
            if setsIt { found.append("~/\(name)") }
        }
        return found
    }

    /// A tmux server keeps the environment of the shell that started it, so a
    /// token removed from the shell profile lives on in every new tmux window
    /// (and in apps that run their sessions in tmux) until the server exits.
    public static func tmuxGlobalEnvironmentHasToken() -> Bool {
        let candidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        guard let tmux = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["show-environment", "-g", variable]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        // Only the name is inspected; the value is never kept.
        return String(decoding: data.prefix(variable.count + 1), as: UTF8.self) == "\(variable)="
    }

    /// The command that clears it from a running tmux server.
    public static let tmuxFix = "tmux set-environment -g -u \(variable)"
}
