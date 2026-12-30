import AppKit
import Foundation
import Observation
import UserNotifications
import VibecomBarCore

@MainActor
@Observable
final class AppModel {
    enum Page: Equatable {
        case accounts
        case addAccount
        case insights
        case settings
    }

    enum SignInState: Equatable {
        case idle
        case waiting(Provider)
        case failed(String)
    }

    private(set) var statuses: [AccountStatus] = []
    private(set) var lastUpdated: Date?
    private(set) var isRefreshing = false
    private(set) var signInState: SignInState = .idle
    /// Tokens spent on this Mac, read live from the CLIs' own transcripts.
    private(set) var tokens: TokenSummary?
    private(set) var isCountingTokens = false
    /// Glides today's count between readings so it reads like a live ticker.
    private(set) var ticker = TokenTicker(duration: 5)
    /// Public leaderboard standing for the user signed in through the Vibecom CLI.
    private(set) var vibecomStanding: VibecomStanding?
    /// Human-readable result of the most recent automatic account decision.
    private(set) var autoSwapActivity: String?
    private(set) var autoSwapActivityIsFailure = false
    /// Why auto swap is or is not switching each provider right now.
    private(set) var autoSwapExplanations: [String] = []
    /// Everything auto swap saw and did, for explaining a switch that did not happen.
    let activityLog: ActivityLog
    /// Why the last switch, manual or automatic, did not happen. Shown on the
    /// accounts page, where the Use button lives.
    private(set) var switchFailure: String?
    /// The account a Use click is currently switching to.
    private(set) var switchingAccountID: UUID?
    /// The account whose limit reset is being used right now.
    private(set) var resettingAccountID: UUID?
    private var autoResetAttempts: [UUID: Date] = [:]
    /// What the last limit reset did, shown until dismissed.
    private(set) var limitResetResult: (message: String, failed: Bool)?
    /// Whether the popover is on screen. Token counting slows down and the
    /// ticker stops animating while it is not.
    private(set) var isPopoverShown = false
    private(set) var relayIsInstalled = false
    private(set) var relayStatusMessage: String?
    /// Where CLAUDE_CODE_OAUTH_TOKEN is set; Claude sessions started with it
    /// ignore every switch.
    private(set) var claudeTokenOverrideSources: [String] = ClaudeTokenOverride.sources()
    /// Running Claude sessions on CLAUDE_CODE_OAUTH_TOKEN that only a restart
    /// can move: their relay predates dropping the token.
    private(set) var strandedTokenSessions = 0
    /// Where Codex pacing stands: the projection behind the Fast mode choice.
    private(set) var pacingExplanation: String?
    /// Whether Vibecom has Fast mode on for new Codex sessions right now.
    private(set) var codexFastModeOn = false
    /// Codex sessions spending purchased credits on a used-up account.
    private(set) var creditBurnWarning: String?
    private(set) var creditBlockNotice: String?
    /// What the token file for another local user holds right now.
    private(set) var serveStatus: ServeStatus = .off
    /// What the Codex login file for another local user holds right now.
    private(set) var codexServeStatus: ServeStatus = .off
    /// Accounts with a saved Compass token (a `claude setup-token` token).
    private(set) var serveTokenAccountIDs: Set<UUID> = []
    var page: Page = .accounts

    var preferences: Preferences {
        didSet {
            guard preferences != oldValue else { return }
            // Sample data must never change the real settings or token file.
            guard !isPreview else { return }
            try? preferencesStore.save(preferences)
            if ServeSettings(preferences: preferences) != ServeSettings(preferences: oldValue) {
                Task { await syncServedLogin() }
            }
            if ServeSettings(codexPreferences: preferences) != ServeSettings(codexPreferences: oldValue) {
                Task { await syncServedCodexLogin() }
            }
            updateAppNapExemption()
            if oldValue.codexPacingEnabled && !preferences.codexPacingEnabled {
                applyCodexSpeed(fast: false)
                pacingExplanation = nil
            }
            if !oldValue.codexPacingEnabled && preferences.codexPacingEnabled {
                // Turning pacing on again hands the setting back to it.
                pacingState.speed.pausedForUser = false
                try? pacingStore.save(pacingState)
            }
            if !preferences.autoSwapEnabled {
                autoSwapAttempts.removeAll()
                autoSwapActivity = nil
                autoSwapActivityIsFailure = false
            }
            restartTimer()
        }
    }

    private let vault: AccountVault
    private let activator: AccountActivator
    private let monitor: AccountMonitor
    private let importer: AccountImporter
    private let preferencesStore: PreferencesStore
    private let environment: CLIEnvironment
    private let support: URL
    private let vibecomProfile: VibecomProfile?
    private let vibecomStandingService: VibecomStandingService
    private let relayController = RelayController()
    private let relayInstaller: RelayInstaller
    private let serveTokens: ServeTokenStore
    private let localUserServer: LocalUserServer
    private let codexUserServer: LocalUserServer

    private var timerTask: Task<Void, Never>?
    private var tokenTask: Task<Void, Never>?
    let ledger = TokenLedger()
    /// Transcripts are re-checked this often while the count is on screen.
    static let tokenInterval: TimeInterval = 5
    /// And this often while nothing shows it, which is most of the time.
    static let backgroundTokenInterval: TimeInterval = 60
    private var signInTask: Task<Void, Never>?
    private var notificationsAuthorized = false
    /// Retries a failed automatic switch on a cooldown, not every refresh.
    private var autoSwapAttempts = AutoSwapAttempts()
    /// Keeps App Nap from stretching the refresh timer while auto swap is on;
    /// a napping menu bar app can otherwise go many minutes between checks.
    private var autoSwapActivityToken: NSObjectProtocol?
    private let pacingStore: CodexPacingStore
    private var pacingState: CodexPacingState
    private let speedController: CodexSpeedController
    private let creditBurnDetector = CreditBurnDetector()
    /// Moves to a sooner-resetting account are retried on a cooldown too.
    private var rebalanceAttempts = AutoSwapAttempts()
    /// When each account's credit burn was last announced.
    private var creditBurnAnnounced: [String: Date] = [:]
    private var terminationObserver: NSObjectProtocol?

    init() {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibecomBar", isDirectory: true)
        self.support = support
        let activityLog = ActivityLog()
        self.activityLog = activityLog

        let files = DiskFileStore()
        let environment = CLIEnvironment.live(files: files)
        self.environment = environment
        let configRoot = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config", isDirectory: true)
        let vibecomData =
            (try? files.read(
                configRoot
                    .appendingPathComponent("vibecom", isDirectory: true)
                    .appendingPathComponent("credentials.json"))) ?? nil
        vibecomProfile = vibecomData.flatMap(VibecomProfile.parse)
        vibecomStandingService = VibecomStandingService()
        vault = AccountVault(secrets: KeychainSecretStore(), files: files, directory: support)
        serveTokens = ServeTokenStore(secrets: KeychainSecretStore())
        localUserServer = LocalUserServer(
            ownership: FileServeOwnershipStore(
                files: files, url: support.appendingPathComponent("served-file.json")),
            log: { activityLog.record($0) })
        // Its own record file: each server only ever touches the file it wrote.
        codexUserServer = LocalUserServer(
            ownership: FileServeOwnershipStore(
                files: files, url: support.appendingPathComponent("served-codex-file.json")),
            log: { activityLog.record("Codex: " + $0) })
        activator = AccountActivator(vault: vault, environment: environment)
        monitor = AccountMonitor(vault: vault, activator: activator, environment: environment)
        importer = AccountImporter(environment: environment)
        preferencesStore = PreferencesStore(
            files: files, url: support.appendingPathComponent("preferences.json"))
        preferences = preferencesStore.load()
        pacingStore = CodexPacingStore(
            files: files, url: support.appendingPathComponent("codex-pacing.json"))
        pacingState = pacingStore.load()
        speedController = CodexSpeedController(
            files: files, configURL: CodexSpeedController.defaultConfigURL)
        let executableDirectory = Bundle.main.executableURL?.deletingLastPathComponent()
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let resources = Bundle.main.resourceURL ?? executableDirectory
        relayInstaller = RelayInstaller(
            relayExecutable: executableDirectory.appendingPathComponent("VibecomRelay"),
            claudePlugin: resources.appendingPathComponent(
                "VibecomRelayClaudePlugin", isDirectory: true))
        relayIsInstalled = Provider.allCases.contains(where: relayInstaller.isInstalled)
        codexFastModeOn = pacingState.speed.managing
        // Fast mode is only on while Vibecom is watching the pace. Put the
        // Codex config back when the app quits.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyCodexSpeed(fast: false) }
        }
        if preferences.liveRelayEnabled {
            repairRelayIfNeeded()
        }
        if preferences.liveRelayEnabled && !relayIsInstalled
            && relayInstaller.providersNeedingRepair.isEmpty
        {
            // Never install the relay merely because the app launched. A relay
            // that was removed stays visibly off until the user enables it.
            preferences.liveRelayEnabled = false
        }
    }

    /// CLI updaters replace their own `~/.local/bin` link. While the user has
    /// Live Handoff on, put the relay back in front of that command; the
    /// updater's newer command becomes the relay's original. A Codex update
    /// doing this used to switch handoff off for Claude sessions too.
    private func repairRelayIfNeeded() {
        let broken = relayInstaller.providersNeedingRepair
        guard preferences.liveRelayEnabled, !broken.isEmpty else { return }
        let names = broken.map(\.displayName).joined(separator: " and ")
        do {
            try relayInstaller.install()
            relayStatusMessage = "Reconnected \(names) to Live Handoff after a CLI update replaced its command."
            activityLog.record("Relay repaired for \(names).")
        } catch {
            relayStatusMessage = "\(names) left Live Handoff after a CLI update: \(error.localizedDescription)"
            activityLog.record("Relay repair failed for \(names): \(error)")
        }
        relayIsInstalled = Provider.allCases.contains(where: relayInstaller.isInstalled)
    }

    private func queueRelayHandoff(
        from source: StoredAccount?, to target: StoredAccount,
        matching: (RelaySession) -> Bool = { _ in true }
    ) -> Int {
        guard preferences.liveRelayEnabled, relayInstaller.isInstalled(target.provider) else {
            activityLog.record(
                "Live Handoff is off for \(target.provider.displayName); running sessions keep their account.")
            return 0
        }
        let count = relayController.queueHandoff(from: source, to: target, matching: matching)
        activityLog.record(
            "Live Handoff: asked \(count) running \(target.provider.displayName) session\(count == 1 ? "" : "s") to move.")
        if target.provider == .claude, !claudeTokenOverrideSources.isEmpty {
            activityLog.record(
                "CLAUDE_CODE_OAUTH_TOKEN is set (\(claudeTokenOverrideSources.joined(separator: ", "))); sessions started with it ignore switches.")
        }
        return count
    }

    // MARK: - Lifecycle

    private var started = false

    /// Safe to call more than once; the menu bar label can appear repeatedly.
    func start() {
        guard !started else { return }
        started = true
        updateAppNapExemption()
        Task {
            await requestNotificationPermission()
            await refresh()
            restartTimer()
        }
        startTokenFeed()
    }

    func startTokenFeed() {
        tokenTask?.cancel()
        isCountingTokens = tokens == nil
        tokenTask = Task { [weak self, ledger] in
            while !Task.isCancelled {
                let summary = await ledger.update(now: Date())
                await MainActor.run {
                    self?.ticker.receive(summary.today.tokens, at: Date())
                    self?.tokens = summary
                    self?.isCountingTokens = false
                }
                let interval = await MainActor.run { self?.tokenFeedInterval } ?? Self.backgroundTokenInterval
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// While an active account is close to a limit, usage is read this often,
    /// so auto swap acts within a minute rather than a full refresh interval.
    static let nearLimitInterval: TimeInterval = 60

    private var tokenFeedInterval: TimeInterval {
        isPopoverShown || preferences.menuBarStyle == .tokensToday
            ? Self.tokenInterval : Self.backgroundTokenInterval
    }

    private func updateAppNapExemption() {
        if preferences.autoSwapEnabled, autoSwapActivityToken == nil {
            autoSwapActivityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Auto swap watches account limits")
        } else if !preferences.autoSwapEnabled, let token = autoSwapActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            autoSwapActivityToken = nil
        }
    }

    func setPopoverShown(_ shown: Bool) {
        guard shown != isPopoverShown else { return }
        isPopoverShown = shown
        // Opening shows a fresh count at once instead of up to a minute old.
        if shown { startTokenFeed() }
    }

    private func restartTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.nextRefreshDelay() ?? 300
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                await self?.refresh()
            }
        }
    }

    private func nextRefreshDelay() -> TimeInterval {
        let interval = TimeInterval(preferences.refreshInterval)
        let nearLimit = statuses.contains { status in
            status.isActive && (status.snapshot?.windows.contains { $0.usedFraction >= 0.9 } ?? false)
        }
        return preferences.autoSwapEnabled && nearLimit
            ? min(interval, Self.nearLimitInterval) : interval
    }

    /// Sample accounts for layout snapshots, so rendering the UI never touches
    /// the keychain (and never puts a password prompt on screen).
    func loadPreviewAccounts(serving: Bool = false) {
        isPreview = true
        let now = Date()
        func window(_ id: String, _ label: String, _ kind: UsageWindow.Kind, _ used: Double, _ hours: Double) -> UsageWindow {
            UsageWindow(id: id, label: label, kind: kind, usedFraction: used, resetsAt: now.addingTimeInterval(hours * 3600))
        }
        func status(_ provider: Provider, _ label: String, _ plan: String, active: Bool, _ windows: [UsageWindow], resets: ResetCredits? = nil) -> AccountStatus {
            AccountStatus(
                account: StoredAccount(provider: provider, label: label, identity: AccountIdentity(email: label, plan: plan)),
                snapshot: UsageSnapshot(provider: provider, windows: windows, plan: plan, email: label, accountID: nil, fetchedAt: now, resetCredits: resets),
                isActive: active)
        }
        statuses = [
            status(.claude, "work@example.com", "claude_max", active: true, [
                window("s", "5-hour session", .session, 0.03, 1.2),
                window("w", "Weekly (all models)", .weekly, 0.01, 152),
                window("f", "Weekly (Fable)", .weeklyModel, 0, 152),
            ]),
            status(.claude, "personal@example.com", "claude_max", active: false, [
                window("s", "5-hour session", .session, 0.86, 0.7),
                window("w", "Weekly (all models)", .weekly, 0.41, 60),
            ]),
            status(.codex, "main@example.com", "pro", active: true, [window("p", "Weekly", .weekly, 0.22, 164)], resets: ResetCredits(available: 1, usableNow: 0)),
            status(.codex, "side@example.com", "pro", active: false, [window("p", "Weekly", .weekly, 1, 26)], resets: ResetCredits(available: 2, usableNow: 1)),
        ]

        var claude = TokenTotals()
        claude.tokens = 84_902_117
        claude.cost = 76.42
        var codex = TokenTotals()
        codex.tokens = 37_541_804
        codex.cost = 31.18
        var preview = TokenSummary()
        preview.today.tokens = claude.tokens + codex.tokens
        preview.today.cost = claude.cost + codex.cost
        preview.week.tokens = 611_804_291
        preview.week.cost = 528.37
        preview.byTool = [.claudeCode: claude, .codex: codex]
        preview.hourly = [0, 0, 0, 0, 0, 0, 400_000, 1_300_000, 3_100_000, 7_800_000,
                          11_200_000, 16_400_000, 22_100_000, 18_700_000, 14_200_000, 9_500_000,
                          8_100_000, 4_900_000, 2_700_000, 1_100_000, 0, 0, 0, 0]
        preview.tokensPerMinute = 18_420
        preview.lastActivity = now
        tokens = preview
        ticker.receive(preview.today.tokens, at: now)
        vibecomStanding = VibecomStanding(
            username: "sola",
            displayName: "Sola",
            rank: VibecomStanding.Rank(
                level: 8, name: "Staff Vibe Engineer", label: "Staff Engineer",
                progress: 0.42, nextName: "Context Maxxer I", tokensToNext: 12_900_000),
            weekly: VibecomStanding.Period(position: 12, tokens: 42_800_000),
            allTime: VibecomStanding.Period(position: 4, tokens: 611_800_000),
            streakDays: 9)
        lastUpdated = now

        if serving {
            preferences.serveLocalUserEnabled = true
            if let active = statuses.first(where: { $0.account.provider == .claude && $0.isActive }) {
                serveTokenAccountIDs = [active.account.id]
                serveStatus = .serving(
                    account: active.account.label, path: preferences.serveLocalUserPath, group: "compassauth")
            }
        }
    }

    // MARK: - Reading usage

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        repairRelayIfNeeded()
        claudeTokenOverrideSources = ClaudeTokenOverride.sources()
        let tokenSessions = relayController.tokenOverrideSessions()
        if tokenSessions.stranded != strandedTokenSessions, tokenSessions.stranded > 0 {
            activityLog.record(
                "\(tokenSessions.stranded) running Claude session\(tokenSessions.stranded == 1 ? " was" : "s were") started with CLAUDE_CODE_OAUTH_TOKEN by an older relay; they stay on that token's account until restarted.")
        }
        strandedTokenSessions = tokenSessions.stranded
        async let refreshedStanding = fetchVibecomStanding()
        let previous = statuses
        let current = await monitor.refreshAll()
        let afterReset = await autoResetIfNeeded(current)
        let swapped = await autoSwapIfNeeded(afterReset)
        let final = await paceCodex(swapped)
        statuses = final
        handOffSessionsOnSpentAccounts(final)
        blockCodexCreditsIfNeeded(final)
        await checkCreditBurn(final)
        hasReadAccounts = true
        await syncServedLogin()
        await syncServedCodexLogin()
        if let refreshedStanding = await refreshedStanding {
            vibecomStanding = refreshedStanding
        }
        lastUpdated = Date()

        let alerts = NotificationPlanner(preferences: preferences)
            .notifications(previous: previous, current: final, now: Date())
        for alert in alerts { post(alert) }
    }

    private func autoSwapIfNeeded(_ current: [AccountStatus]) async -> [AccountStatus] {
        let activeClaude = current.first { $0.account.provider == .claude && $0.isActive }
        let claudeModel = activeClaude.flatMap { relayController.latestClaudeModel(for: $0.account) }
            ?? configuredClaudeModel()
        let owners = await monitor.lastLiveOwners
        for status in current { activityLog.record(AutoSwapPlanner.logLine(for: status)) }
        for (provider, owner) in owners.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            activityLog.record("\(provider.displayName) live login: \(describe(owner, in: current))")
        }
        autoSwapExplanations = Provider.allCases.compactMap {
            AutoSwapPlanner.explanation(for: $0, in: current, claudeModel: claudeModel)
        }
        guard preferences.autoSwapEnabled else {
            activityLog.record("Auto swap is off.")
            return current
        }
        for explanation in autoSwapExplanations { activityLog.record(explanation) }

        autoSwapAttempts.reconcile(with: current, claudeModel: claudeModel)

        var switched = false
        for decision in AutoSwapPlanner.decisions(in: current, claudeModel: claudeModel) {
            guard autoSwapAttempts.shouldAttempt(decision, now: Date()) else {
                activityLog.record(
                    "\(decision.provider.displayName): waiting to retry the failed switch to \(decision.to.label).")
                continue
            }
            autoSwapAttempts.record(decision, at: Date())
            activityLog.record(
                "Auto swap: \(decision.provider.displayName) \(decision.from.label) → \(decision.to.label)")
            do {
                try await monitor.activate(decision.to)
                if decision.provider == .claude {
                    await syncServedLogin(active: decision.to)
                } else {
                    await syncServedCodexLogin(active: decision.to)
                }
                switched = true
                switchFailure = nil
                autoSwapActivityIsFailure = false
                activityLog.record("Auto swap succeeded.")
                let relays = queueRelayHandoff(from: decision.from, to: decision.to) { session in
                    guard decision.provider == .claude,
                        let source = activeClaude,
                        let target = current.first(where: { $0.account.id == decision.to.id })
                    else { return true }
                    let model = session.model ?? claudeModel
                    return AutoSwapPlanner.isNearLimit(source, claudeModel: model)
                        && !AutoSwapPlanner.relevantWindows(target, claudeModel: model).isEmpty
                        && !AutoSwapPlanner.isNearLimit(target, claudeModel: model)
                }
                if relays > 0 {
                    autoSwapActivity = "Moving \(relays) live \(decision.provider.displayName) session\(relays == 1 ? "" : "s") after the current turn."
                } else {
                    autoSwapActivity = decision.successMessage
                }
                if decision.requiresProcessRestart && relays == 0 {
                    post(
                        id: "auto-swap-codex-\(decision.to.id.uuidString)",
                        title: "Codex account changed",
                        body: "Quit the limited Codex session, then run codex resume to continue on the new account.")
                }
            } catch {
                let reason = Self.describeSwitchFailure(error)
                activityLog.record("Auto swap failed: \(reason) [\(error)]")
                autoSwapActivity = "Couldn't switch \(decision.provider.displayName): \(reason)"
                autoSwapActivityIsFailure = true
                switchFailure =
                    "Auto swap couldn't move \(decision.provider.displayName) to \(decision.to.label): \(reason)"
                post(
                    id: "auto-swap-failed-\(decision.from.id.uuidString)",
                    title: "\(decision.provider.displayName) account not switched",
                    body: "\(decision.from.label) is nearly spent, but switching to \(decision.to.label) failed: \(reason)")
            }
        }

        // Re-read once so the Active badge and menu-bar title immediately
        // reflect successful switches without recursively applying the policy.
        return switched ? await monitor.refreshAll() : current
    }

    // MARK: - Codex pacing

    /// Records the reading, moves new sessions to the running window that
    /// resets soonest, and turns Fast mode on or off from the projected pace.
    private func paceCodex(_ current: [AccountStatus]) async -> [AccountStatus] {
        let now = Date()
        pacingState.history.record(current, fast: pacingState.speed.managing, at: now)
        defer { try? pacingStore.save(pacingState) }
        guard preferences.codexPacingEnabled else {
            if pacingState.speed.managing { applyCodexSpeed(fast: false) }
            pacingExplanation = nil
            return current
        }

        var result = current
        if let decision = CodexRebalancer.decision(in: current, now: now),
            rebalanceAttempts.shouldAttempt(decision, now: now)
        {
            rebalanceAttempts.record(decision, at: now)
            activityLog.record(
                "Pacing: Codex \(decision.from.label) → \(decision.to.label), whose week resets sooner.")
            do {
                try await monitor.activate(decision.to)
                autoSwapActivity = "New Codex sessions use \(decision.to.label), whose week resets sooner."
                autoSwapActivityIsFailure = false
                result = await monitor.refreshAll()
            } catch {
                activityLog.record("Pacing switch failed: \(Self.describeSwitchFailure(error)) [\(error)]")
            }
        }

        guard !pacingState.speed.pausedForUser else {
            pacingExplanation =
                "You changed Codex's service_tier yourself, so pacing leaves it alone. Turn pacing off and on to hand it back."
            return result
        }
        let plan = CodexPacer.plan(
            statuses: result, rate: pacingState.history.standardRate(now: now),
            currentlyFast: pacingState.speed.managing, now: now)
        pacingExplanation = plan.explanation
        activityLog.record(plan.explanation)
        applyCodexSpeed(fast: plan.fast)
        return result
    }

    private func applyCodexSpeed(fast: Bool) {
        do {
            switch try speedController.apply(fast: fast, state: &pacingState.speed) {
            case .unchanged:
                break
            case .enabledFast:
                activityLog.record("Pacing: Fast mode on for new Codex sessions (service_tier = \"fast\").")
            case .restored:
                activityLog.record("Pacing: Fast mode off; Codex config restored.")
            case .userTookOver(let value):
                activityLog.record(
                    "Pacing: service_tier was changed outside vibecom bar (now \(value ?? "unset")); leaving it alone.")
                pacingExplanation =
                    "You changed Codex's service_tier yourself, so pacing leaves it alone. Turn pacing off and on to hand it back."
            }
        } catch {
            activityLog.record("Pacing: couldn't update the Codex config: \(error)")
        }
        codexFastModeOn = pacingState.speed.managing
        try? pacingStore.save(pacingState)
    }

    // MARK: - Credit guard

    private func blockCodexCreditsIfNeeded(_ current: [AccountStatus]) {
        guard preferences.blockCodexCredits, relayInstaller.isInstalled(.codex) else {
            creditBlockNotice = nil
            return
        }
        var blocked = 0
        for status in current where status.account.provider == .codex {
            guard status.snapshot?.windows.contains(where: \.isExhausted) == true else { continue }
            blocked += relayController.queueCreditBlock(for: status.account)
        }
        if blocked > 0 {
            creditBlockNotice =
                "Credit protection queued a stop for \(blocked) Codex session\(blocked == 1 ? "" : "s"). Each finishes its current turn before closing."
            activityLog.record(creditBlockNotice!)
        }
    }

    /// A used-up account that is no longer the active one never triggers an
    /// auto swap, so sessions still running on it were never asked to move
    /// and went on spending credits. Ask them to move to the active account.
    private func handOffSessionsOnSpentAccounts(_ current: [AccountStatus]) {
        guard preferences.autoSwapEnabled, preferences.liveRelayEnabled else { return }
        for provider in Provider.allCases where relayInstaller.isInstalled(provider) {
            let accounts = current.filter { $0.account.provider == provider }
            guard let active = accounts.first(where: \.isActive), !AutoSwapPlanner.isNearLimit(active)
            else { continue }
            if provider == .claude {
                // Their account is unknown, so no switch ever reaches them;
                // auto swap means the active account is the one to use.
                let fallback = configuredClaudeModel()
                let count = relayController.queueTokenHandoff(to: active.account) {
                    !AutoSwapPlanner.isNearLimit(active, claudeModel: $0.model ?? fallback)
                }
                if count > 0 {
                    activityLog.record(
                        "Live Handoff: \(count) Claude session\(count == 1 ? " runs" : "s run") on CLAUDE_CODE_OAUTH_TOKEN; moving to \(active.account.label) after the current turn.")
                    autoSwapActivity = "Moving \(count) Claude session\(count == 1 ? "" : "s") off CLAUDE_CODE_OAUTH_TOKEN to \(active.account.label)."
                    autoSwapActivityIsFailure = false
                }
            }
            for spent in accounts where !spent.isActive && AutoSwapPlanner.isNearLimit(spent) {
                let fallback = provider == .claude ? configuredClaudeModel() : nil
                let count = relayController.queueHandoff(from: spent.account, to: active.account) {
                    !AutoSwapPlanner.isNearLimit(active, claudeModel: $0.model ?? fallback)
                }
                guard count > 0 else { continue }
                activityLog.record(
                    "Live Handoff: \(count) \(provider.displayName) session\(count == 1 ? " is" : "s are") still on spent \(spent.account.label); moving to \(active.account.label) after the current turn.")
                autoSwapActivity = "Moving \(count) \(provider.displayName) session\(count == 1 ? "" : "s") off \(spent.account.label), which is used up."
                autoSwapActivityIsFailure = false
            }
        }
    }

    private func checkCreditBurn(_ current: [AccountStatus]) async {
        // Reads the end of every active transcript; keep it off the main thread.
        let detector = creditBurnDetector
        let burns = await Task.detached(priority: .utility) {
            detector.burns(statuses: current)
        }.value
        guard !burns.isEmpty else {
            creditBurnWarning = nil
            return
        }
        let roomy = current
            .filter { $0.account.provider == .codex && !AutoSwapPlanner.isNearLimit($0) && $0.error == nil }
            .min { ($0.headline?.usedFraction ?? 1) < ($1.headline?.usedFraction ?? 1) }
        let destination = roomy.map { " \($0.account.label) still has room." } ?? ""
        let lines = burns.map { burn -> String in
            let who = burn.accountLabel ?? "a used-up account"
            let sessions = "\(burn.sessions) Codex session\(burn.sessions == 1 ? "" : "s")"
            return "\(sessions) on \(who) spent \(Self.creditsText(burn.creditsSpent)) credits in the last hour"
        }
        creditBurnWarning =
            "Codex is paying with credits: \(lines.joined(separator: "; ")). That account's weekly allowance is used up.\(destination) Interactive sessions move after their current turn; quit scripted runs (codex exec) or let them finish."
        let now = Date()
        for burn in burns {
            let key = burn.accountID?.uuidString ?? "unknown"
            activityLog.record(
                "Credit guard: \(burn.sessions) session(s) on \(burn.accountLabel ?? "an unknown account") spent \(Self.creditsText(burn.creditsSpent)) credits: \(burn.sessionFiles.map(\.lastPathComponent).joined(separator: ", "))")
            if let last = creditBurnAnnounced[key], now.timeIntervalSince(last) < 3600 { continue }
            creditBurnAnnounced[key] = now
            post(
                id: "credit-burn-\(key)-\(Int(now.timeIntervalSince1970))",
                title: "Codex is spending credits",
                body: "\(burn.sessions) session\(burn.sessions == 1 ? "" : "s") on \(burn.accountLabel ?? "a used-up account") spent \(Self.creditsText(burn.creditsSpent)) credits.\(destination)")
        }
    }

    private static func creditsText(_ credits: Double) -> String {
        credits.formatted(.number.precision(.fractionLength(0)))
    }

    private func configuredClaudeModel() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let model = env["ANTHROPIC_MODEL"], !model.isEmpty { return model }
        let home = env["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        guard let data = try? Data(contentsOf: home.appendingPathComponent("settings.json")),
            let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return settings["model"] as? String
    }

    private func fetchVibecomStanding() async -> VibecomStanding? {
        guard let vibecomProfile else { return nil }
        return try? await vibecomStandingService.fetch(vibecomProfile)
    }

    var menuBarText: String {
        MenuBarTitle.text(for: statuses, style: preferences.menuBarStyle, tokens: tokens)
    }

    func statuses(for provider: Provider) -> [AccountStatus] {
        statuses
            .filter { $0.account.provider == provider }
            .sorted { lhs, rhs in
                if lhs.isActive != rhs.isActive { return lhs.isActive }
                return lhs.account.sortIndex < rhs.account.sortIndex
            }
    }

    var hasAccounts: Bool { !statuses.isEmpty }

    // MARK: - Switching

    func activate(_ status: AccountStatus) async {
        guard switchingAccountID == nil else { return }
        switchingAccountID = status.id
        switchFailure = nil
        defer { switchingAccountID = nil }
        do {
            let source = statuses.first {
                $0.account.provider == status.account.provider && $0.isActive
            }?.account
            activityLog.record(
                "Use: \(status.account.provider.displayName) → \(status.account.label)")
            try await monitor.activate(status.account)
            if status.account.provider == .claude {
                // Follow the switch at once rather than after the next read.
                await syncServedLogin(active: status.account)
            } else {
                await syncServedCodexLogin(active: status.account)
            }
            let relays = queueRelayHandoff(from: source, to: status.account)
            if relays > 0 {
                autoSwapActivity = "Moving \(relays) live \(status.account.provider.displayName) session\(relays == 1 ? "" : "s") after the current turn."
            } else if status.account.provider == .codex {
                autoSwapActivity =
                    "Codex account changed. Restart Codex and resume this session to use it."
                post(
                    id: "manual-swap-codex-\(status.id.uuidString)",
                    title: "Codex account changed",
                    body: "Quit the current Codex session, then run codex resume to continue on this account.")
            }
            await refresh()
        } catch {
            activityLog.record("Use failed: \(error)")
            switchFailure =
                "Couldn't switch to \(status.account.label): \(Self.describeSwitchFailure(error))"
        }
    }

    func dismissSwitchFailure() { switchFailure = nil }

    // MARK: - Limit resets

    /// Spends one of the account's one-time limit resets, then reads usage
    /// again so the refilled limit shows straight away.
    func useLimitReset(_ reset: LimitReset, on status: AccountStatus) async {
        guard resettingAccountID == nil else { return }
        resettingAccountID = status.id
        limitResetResult = nil
        defer { resettingAccountID = nil }
        let name = "\(status.account.provider.displayName) \(status.account.label)"
        activityLog.record("Limit reset: using \(reset.title) on \(name).")
        do {
            let outcome = try await monitor.useLimitReset(reset, on: status.account)
            let message = outcome.message(for: status.account.label)
            activityLog.record("Limit reset: \(message)")
            limitResetResult = (message, !outcome.succeeded)
            if outcome.succeeded {
                post(
                    id: "limit-reset-\(status.id.uuidString)-\(Date().timeIntervalSince1970)",
                    title: "\(status.account.provider.displayName) limits reset",
                    body: message)
            }
        } catch {
            activityLog.record("Limit reset failed on \(name): \(error)")
            limitResetResult = (
                "Couldn't use the reset on \(status.account.label): \(Self.describeSwitchFailure(error)). Nothing was spent unless the provider says otherwise.",
                true)
        }
        await refresh()
    }

    func dismissLimitResetResult() { limitResetResult = nil }

    func isAutoResetOn(for status: AccountStatus) -> Bool {
        preferences.autoResetAccountIDs.contains(status.id)
    }

    func setAutoReset(_ on: Bool, for status: AccountStatus) {
        var ids = preferences.autoResetAccountIDs.filter { $0 != status.id }
        if on { ids.append(status.id) }
        preferences.autoResetAccountIDs = ids
        activityLog.record(
            "Auto reset \(on ? "on" : "off") for \(status.account.provider.displayName) \(status.account.label).")
    }

    /// When every account of a provider is spent, uses a full limit reset on
    /// the opted-in account whose weekly reset is furthest away, then reads
    /// usage again so auto swap can move to it in the same refresh.
    private func autoResetIfNeeded(_ current: [AccountStatus]) async -> [AccountStatus] {
        let enabled = Set(preferences.autoResetAccountIDs)
        guard !enabled.isEmpty else { return current }
        for line in AutoResetPlanner.explanation(in: current, enabled: enabled) {
            activityLog.record(line)
        }
        var used = false
        let active = current.first { $0.isActive && $0.account.provider == .claude }
        let model = active.flatMap { relayController.latestClaudeModel(for: $0.account) } ?? configuredClaudeModel()
        for decision in AutoResetPlanner.decisions(in: current, enabled: enabled, claudeModel: model) {
            let account = decision.account
            // One try per account per half hour: a refused reset is kept, and
            // asking every minute would only repeat the refusal.
            if let last = autoResetAttempts[account.id], Date().timeIntervalSince(last) < 30 * 60 {
                continue
            }
            autoResetAttempts[account.id] = Date()
            let name = "\(account.provider.displayName) \(account.label)"
            let week = decision.weeklyResetsAt.map {
                " (its week resets in \(UsageFormatter.countdown(to: $0, from: Date())))"
            } ?? ""
            activityLog.record(
                "Auto reset: every \(account.provider.displayName) account is spent; using a \(decision.reset.shortName) on \(account.label)\(week).")
            do {
                let outcome = try await monitor.useLimitReset(decision.reset, on: account)
                let message = outcome.message(for: account.label)
                activityLog.record("Auto reset: \(message)")
                limitResetResult = (message, !outcome.succeeded)
                post(
                    id: "auto-reset-\(account.id.uuidString)-\(Date().timeIntervalSince1970)",
                    title: outcome.succeeded ? "\(account.provider.displayName) limits reset" : "Auto reset didn't run",
                    body: message)
                used = used || outcome.succeeded
            } catch {
                activityLog.record("Auto reset failed on \(name): \(error)")
                limitResetResult = (
                    "Auto reset couldn't use the reset on \(account.label): \(Self.describeSwitchFailure(error)).",
                    true)
            }
        }
        return used ? await monitor.refreshAll() : current
    }

    /// Hidden until the next reading still finds credits being spent.
    func dismissCreditBurnWarning() { creditBurnWarning = nil }

    func revealActivityLog() {
        NSWorkspace.shared.activateFileViewerSelecting([activityLog.url])
    }

    private func describe(_ owner: LiveLoginOwner, in statuses: [AccountStatus]) -> String {
        switch owner {
        case .account(let id):
            return statuses.first { $0.id == id }?.account.label ?? "a saved account"
        case .someoneElse: return "an account that isn't saved in vibecom bar"
        case .signedOut: return "signed out"
        case .unknown: return "couldn't be read or identified"
        }
    }

    static func describeSwitchFailure(_ error: Error) -> String {
        switch error {
        case SwitchError.savedLoginExpired:
            return "Its saved login has expired. Sign in to it again from Add Account; the account in use was left alone."
        case is UsageError, is URLError:
            return "Couldn't reach the provider to check the saved login. Try again when you're online."
        case VaultError.missingExternalSecret:
            return "Claude Code isn't signed in on this Mac. Run `claude` and sign in once, then try again."
        case VaultError.missingSecret:
            return "This account's saved login is missing. Remove it and add it again."
        case StoreError.securityToolTimedOut:
            return "macOS Keychain didn't respond in time. Unlock Keychain Access and try again."
        case StoreError.writeNotVerified:
            return "Keychain didn't confirm the new login. Run `claude auth status` to check Claude Code is still signed in."
        case StoreError.securityTool(let status):
            return "macOS Keychain refused the change (security exited \(status))."
        default:
            return error.localizedDescription
        }
    }

    func setLiveRelayEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try relayInstaller.install()
                relayIsInstalled = Provider.allCases.contains(where: relayInstaller.isInstalled)
                preferences.liveRelayEnabled = true
                relayStatusMessage = "Ready. New Claude and Codex sessions can move accounts between turns."
            } else {
                try relayInstaller.uninstall()
                relayIsInstalled = false
                preferences.liveRelayEnabled = false
                relayStatusMessage = "Off. Your original Claude and Codex commands were restored."
            }
        } catch {
            relayIsInstalled = Provider.allCases.contains(where: relayInstaller.isInstalled)
            preferences.liveRelayEnabled = relayIsInstalled
            relayStatusMessage = error.localizedDescription
        }
    }

    func adoptExistingSession(provider: Provider, sessionID: String) {
        let identifier = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            relayStatusMessage = "Enter the session ID you want to resume."
            return
        }
        do {
            try TerminalRunner.resume(
                provider: provider, sessionID: identifier,
                relayEnabled: preferences.liveRelayEnabled && relayIsInstalled)
            relayStatusMessage = "Opened the session in a new relay-managed terminal."
        } catch {
            relayStatusMessage = error.localizedDescription
        }
    }

    func remove(_ status: AccountStatus) async {
        try? await vault.remove(status.account.id)
        try? await serveTokens.remove(for: status.account.id)
        serveTokenAccountIDs.remove(status.account.id)
        await refresh()
    }

    // MARK: - Serving another local user

    /// The active saved Claude account as of the last read, or nil before the
    /// first read finishes.
    private var activeClaudeAccount: StoredAccount? {
        statuses.first { $0.account.provider == .claude && $0.isActive }?.account
    }

    private var hasReadAccounts = false
    private var hasListedServeTokens = false
    /// Set for snapshot sample data, which never touches disk or the keychain.
    private var isPreview = false

    /// Writes the active account's Compass token to the shared file, or
    /// removes it. Before the first read the active account is unknown, so
    /// nothing is touched yet; launch syncs once that read completes.
    private func syncServedLogin(active: StoredAccount? = nil) async {
        guard !isPreview, hasReadAccounts || active != nil else { return }
        // Listed once; setting and removing a token keep the set current after that.
        if !hasListedServeTokens, let ids = try? await serveTokens.accountIDs() {
            serveTokenAccountIDs = ids
            hasListedServeTokens = true
        }
        serveStatus = await localUserServer.sync(
            settings: ServeSettings(preferences: preferences),
            active: active ?? activeClaudeAccount,
            tokens: serveTokens)
    }

    /// When an early Codex renewal for the served copy was last tried, so a
    /// failing one is retried every half hour rather than on every refresh.
    private var codexEarlyRenewalAttempts: [UUID: Date] = [:]
    private static let codexEarlyRenewalRetry: TimeInterval = 30 * 60

    private var activeCodexAccount: StoredAccount? {
        statuses.first { $0.account.provider == .codex && $0.isActive }?.account
    }

    /// Writes an access-only copy of the active Codex login for the other user,
    /// or removes it. A login with under `CodexServe.renewBelow` left is renewed
    /// here first, so the served copy keeps days of life; if that fails and less
    /// than a day is left, the file is removed and the other user pauses.
    private func syncServedCodexLogin(active: StoredAccount? = nil) async {
        guard !isPreview, hasReadAccounts || active != nil else { return }
        let settings = ServeSettings(codexPreferences: preferences)
        let account = active ?? activeCodexAccount
        var credentials: CodexCredentials?
        if settings.isEnabled, let account, account.provider == .codex {
            if case .codex(let saved) = try? await vault.secret(for: account.id) {
                credentials = saved
                let lastTry = codexEarlyRenewalAttempts[account.id]
                if CodexServe.needsRenewal(saved, now: Date()),
                    lastTry.map({ Date().timeIntervalSince($0) >= Self.codexEarlyRenewalRetry }) ?? true
                {
                    codexEarlyRenewalAttempts[account.id] = Date()
                    do {
                        try await monitor.renewCredentials(for: account)
                        activityLog.record("Codex: renewed \(account.label) early so the served copy keeps its life.")
                        if case .codex(let renewed) = try? await vault.secret(for: account.id) {
                            credentials = renewed
                        }
                    } catch {
                        activityLog.record("Codex: couldn't renew \(account.label) early (\(type(of: error))).")
                    }
                }
            }
        }
        codexServeStatus = codexUserServer.sync(codex: settings, active: account, credentials: credentials)
    }

    func hasServeToken(_ status: AccountStatus) -> Bool {
        serveTokenAccountIDs.contains(status.account.id)
    }

    /// Saves a pasted `claude setup-token` token for an account. Returns why it
    /// was refused, or nil once saved. The token is never logged.
    func setServeToken(_ raw: String, for status: AccountStatus) async -> String? {
        guard status.account.provider == .claude else { return "Only Claude accounts can serve another user." }
        var savedLogin: ClaudeCredentials?
        if case .claude(let credentials) = try? await vault.secret(for: status.account.id) {
            savedLogin = credentials
        }
        do {
            let token = try ServeToken.validate(raw, savedLogin: savedLogin)
            try await serveTokens.set(token, for: status.account.id)
        } catch let error as ServeTokenError {
            return error.message
        } catch {
            return "Couldn't save the token in the keychain: \(Self.describeSwitchFailure(error))"
        }
        serveTokenAccountIDs.insert(status.account.id)
        activityLog.record("Compass token saved for \(status.account.label).")
        await syncServedLogin()
        return nil
    }

    func removeServeToken(for status: AccountStatus) async {
        do {
            try await serveTokens.remove(for: status.account.id)
            serveTokenAccountIDs.remove(status.account.id)
            activityLog.record("Compass token removed for \(status.account.label).")
        } catch {
            activityLog.record("Couldn't remove the Compass token for \(status.account.label): \(error)")
        }
        await syncServedLogin()
    }

    func revealServeFolder() {
        let folder = URL(fileURLWithPath: preferences.serveLocalUserPath).deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    func rename(_ status: AccountStatus, to label: String) async {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = try? await vault.rename(status.account.id, to: trimmed)
        await refresh()
    }

    // MARK: - Adding accounts

    /// Captures whoever is signed in to the CLI right now.
    func captureActiveLogin(for provider: Provider) async {
        do {
            let captured =
                provider == .claude
                ? try importer.captureActiveClaudeLogin()
                : try importer.captureActiveCodexLogin()
            try await vault.add(
                provider: provider, identity: captured.identity, secret: captured.secret)
            signInState = .idle
            page = .accounts
            await refresh()
        } catch ImportError.noActiveLogin(let provider) {
            signInState = .failed(
                "No \(provider.displayName) login found. Sign in with the CLI first, or use guided sign-in.")
        } catch ImportError.cannotReadUsage {
            signInState = .failed(
                "That login came from `claude setup-token`, which can't read usage. Use /login instead.")
        } catch {
            signInState = .failed(error.localizedDescription)
        }
    }

    /// Opens Terminal on a sign-in that runs in its own config directory, so
    /// the account currently signed in stays signed in, then captures it.
    func startGuidedSignIn(for provider: Provider) {
        signInTask?.cancel()
        signInState = .waiting(provider)

        let profile = support
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        signInTask = Task { [weak self] in
            guard let self else { return }
            do {
                let before = try KeychainSecretStore().services(withPrefix: "Claude Code-credentials")
                try TerminalRunner.run(
                    provider == .claude
                        ? GuidedLogin.claude(configDir: profile)
                        : GuidedLogin.codex(codexHome: profile),
                    title: "Sign in to \(provider.displayName) for vibecom bar",
                    in: profile)

                let captured = try await self.waitForLogin(
                    provider: provider, profile: profile, keychainBefore: before)
                try await self.vault.add(
                    provider: provider, identity: captured.identity, secret: captured.secret)
                self.signInState = .idle
                self.page = .accounts
                await self.refresh()
            } catch is CancellationError {
                self.signInState = .idle
            } catch {
                self.signInState = .failed(Self.describe(error))
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        signInState = .idle
    }

    /// Polls for the credentials the sign-in writes. A Claude sign-in under its
    /// own config directory lands in a keychain item named after a hash of that
    /// directory, so the new item is found by comparing the list before and after.
    private func waitForLogin(provider: Provider, profile: URL, keychainBefore: [String]) async throws
        -> CapturedLogin
    {
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline {
            try Task.checkCancellation()
            switch provider {
            case .claude:
                let after = try KeychainSecretStore().services(withPrefix: "Claude Code-credentials")
                if let service = ClaudeKeychain.newService(before: keychainBefore, after: after) {
                    do {
                        return try importer.captureClaudeLogin(
                            keychainService: service, configDir: profile)
                    } catch ImportError.noActiveLogin {
                        // Claude can create the item just before its contents
                        // are complete. Retry only that transient condition.
                    } catch {
                        // A denied keychain read must stop. Swallowing it here
                        // used to ask again every two seconds for ten minutes.
                        throw error
                    }
                }
            case .codex:
                if let captured = try? importer.captureCodexLogin(fromCodexHome: profile) {
                    return captured
                }
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw SignInError.timedOut
    }

    enum SignInError: Error { case timedOut }

    private static func describe(_ error: Error) -> String {
        switch error {
        case SignInError.timedOut:
            return "Timed out waiting for the sign-in to finish."
        case ImportError.cannotReadUsage:
            return "That login can't read usage. Sign in with /login rather than setup-token."
        case TerminalRunner.RunError.cliMissing(let name):
            return "Couldn't find the `\(name)` command. Open it once in Terminal, then try again."
        default:
            return error.localizedDescription
        }
    }

    // MARK: - Alerts

    private func requestNotificationPermission() async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        // An unsigned build has no notification entitlement; the app still works.
        notificationsAuthorized =
            (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    private func post(_ alert: UsageNotification) {
        post(id: alert.id, title: alert.title, body: alert.body)
    }

    private func post(id: String, title: String, body: String) {
        guard notificationsAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}
