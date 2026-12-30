import ServiceManagement
import SwiftUI
import VibecomBarCore

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var adoptionProvider: Provider = .codex
    @State private var adoptionSessionID = ""
    @State private var showingAdoptionConfirmation = false
    @State private var draftServePath: String?
    @State private var draftCodexServePath: String?
    @State private var showingServeSetup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            group("Menu Bar") {
                row("Show") {
                    Picker("Show", selection: $model.preferences.menuBarStyle) {
                        ForEach(MenuBarStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                Divider().padding(.leading, 12)
                row("Check limits every") {
                    Picker("Check limits every", selection: $model.preferences.refreshInterval) {
                        ForEach([60.0, 120, 300, 600, 900, 1800], id: \.self) { seconds in
                            Text(seconds < 3600 ? "\(Int(seconds / 60)) min" : "1 hour").tag(seconds)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }

            group("Auto Swap") {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Switch accounts at 99%")
                            .font(.system(size: 12))
                        Text("Uses the available account whose usage resets soonest.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle("Switch accounts at 99%", isOn: $model.preferences.autoSwapEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                if model.preferences.autoSwapEnabled {
                    Divider().padding(.leading, 12)
                    HStack(spacing: 5) {
                        Image(
                            systemName: model.autoSwapActivity == nil
                                ? "eye"
                                : model.autoSwapActivityIsFailure
                                    ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .foregroundStyle(model.autoSwapActivityIsFailure ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        Text(model.autoSwapActivity ?? "Watching Claude Code and Codex.")
                            .lineLimit(3)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 7)
                    .padding(.bottom, model.autoSwapExplanations.isEmpty ? 7 : 3)

                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.autoSwapExplanations, id: \.self) { line in
                            Text(line)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button("Show activity log") { model.revealActivityLog() }
                            .buttonStyle(.link)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 7)
                }
            }

            group("Codex Pacing") {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pace Codex to each reset")
                            .font(.system(size: 12))
                        Text("Uses the account whose week resets soonest, and turns on Fast mode for new sessions when your pace would leave allowance unused at the reset.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle("Pace Codex to each reset", isOn: $model.preferences.codexPacingEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                if model.preferences.codexPacingEnabled {
                    Divider().padding(.leading, 12)
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: model.codexFastModeOn ? "hare.fill" : "tortoise")
                            .foregroundStyle(model.codexFastModeOn ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        Text(model.pacingExplanation ?? "Checking your Codex pace…")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }
            }

            group("Credit Protection") {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Block Codex credit use")
                            .font(.system(size: 12))
                        Text("Stops relayed interactive Codex sessions after their current turn when an account limit is spent.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle("Block Codex credit use", isOn: $model.preferences.blockCodexCredits)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Text("Applies to Codex CLI sessions launched through Vibecom’s relay. It does not control Codex app sessions or scripted codex exec runs.")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 7)
            }

            group("Live Sessions") {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Live account handoff")
                            .font(.system(size: 12))
                        Text("Moves newly launched sessions between turns. Anything already open stays untouched.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle(
                        "Live account handoff",
                        isOn: Binding(
                            get: { model.preferences.liveRelayEnabled && model.relayIsInstalled },
                            set: { model.setLiveRelayEnabled($0) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                if !model.claudeTokenOverrideSources.isEmpty || model.strandedTokenSessions > 0 {
                    Divider().padding(.leading, 12)
                    Label {
                        Text(tokenOverrideMessage)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }

                if let message = model.relayStatusMessage {
                    Divider().padding(.leading, 12)
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }

                Divider().padding(.leading, 12)
                VStack(alignment: .leading, spacing: 7) {
                    Text("Adopt an existing session")
                        .font(.system(size: 12, weight: .medium))
                    Text("Resume a conversation opened before Live Handoff was enabled.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Picker("Provider", selection: $adoptionProvider) {
                            ForEach(Provider.allCases) { provider in
                                Text(provider.displayName).tag(provider)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()

                        TextField("Session ID", text: $adoptionSessionID)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))

                        Button("Adopt…") { showingAdoptionConfirmation = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(adoptionSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || !model.preferences.liveRelayEnabled || !model.relayIsInstalled)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .alert("Resume this session through Vibecom?", isPresented: $showingAdoptionConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Resume Session") {
                        model.adoptExistingSession(
                            provider: adoptionProvider, sessionID: adoptionSessionID)
                        adoptionSessionID = ""
                    }
                } message: {
                    Text("First exit the original \(adoptionProvider.displayName) session after it reaches a safe stopping point. Vibecom will open the same conversation in a new relay-managed Terminal window. The old process is not closed for you.")
                }
            }

            group("Serve Another User") {
                serveAnotherUser
                Divider().padding(.leading, 12)
                serveCodex
            }

            group("Privacy") {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Blur account names")
                            .font(.system(size: 12))
                        Text("Keeps emails private in the popover and screenshots.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 8)
                    Toggle("Blur account names", isOn: $model.preferences.blurAccountNames)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }

            group("Notifications") {
                toggle(
                    "Warn at 80% and 95%",
                    isOn: Binding(
                        get: { !model.preferences.alertThresholds.isEmpty },
                        set: { model.preferences.alertThresholds = $0 ? [0.8, 0.95] : [] }))
                Divider().padding(.leading, 12)
                toggle("Tell me when a limit resets", isOn: $model.preferences.notifyOnReset)
            }

            group("General") {
                toggle("Open at login", isOn: launchAtLogin)
            }

            Text("Right-click an account to rename or remove it.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 4)
        }
    }

    @ViewBuilder
    private var serveAnotherUser: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Serve another local user")
                    .font(.system(size: 12))
                Text("Gives another macOS user on this Mac the active Claude account's Compass token, and follows every switch.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("Serve another local user", isOn: $model.preferences.serveLocalUserEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)

        if model.preferences.serveLocalUserEnabled {
            Divider().padding(.leading, 12)
            VStack(alignment: .leading, spacing: 6) {
                Text("Token file")
                    .font(.system(size: 11, weight: .medium))
                HStack(spacing: 6) {
                    TextField(ServeSettings.defaultPath, text: servePathBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10, design: .monospaced))
                        .onSubmit(applyServePath)
                    Button("Apply", action: applyServePath)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(draftServePath == nil || draftServePath == model.preferences.serveLocalUserPath)
                }
                if let draft = draftServePath, let problem = ServeSettings.problem(with: draft) {
                    Text(problem)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }

                Label {
                    Text(model.serveStatus.message(showingAccount: !model.preferences.blurAccountNames))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: Self.icon(for: model.serveStatus))
                        .foregroundStyle(Self.tint(for: model.serveStatus))
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)

                HStack(spacing: 10) {
                    Button(showingServeSetup ? "Hide setup" : "Setup…") { showingServeSetup.toggle() }
                        .buttonStyle(.link)
                    Button("Show folder") { model.revealServeFolder() }
                        .buttonStyle(.link)
                    Button("Show activity log") { model.revealActivityLog() }
                        .buttonStyle(.link)
                }
                .font(.system(size: 10))

                if showingServeSetup {
                    serveSetupNotes
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var serveCodex: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Serve Codex too")
                    .font(.system(size: 12))
                Text("Gives that user an access-only copy of the active Codex login. vibecom bar keeps the refresh token and renews early, so neither side signs the other out.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("Serve Codex too", isOn: $model.preferences.serveCodexEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)

        if model.preferences.serveCodexEnabled {
            Divider().padding(.leading, 12)
            VStack(alignment: .leading, spacing: 6) {
                Text("Codex login file")
                    .font(.system(size: 11, weight: .medium))
                HStack(spacing: 6) {
                    TextField(ServeSettings.codexDefaultPath, text: codexServePathBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10, design: .monospaced))
                        .onSubmit(applyCodexServePath)
                    Button("Apply", action: applyCodexServePath)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(draftCodexServePath == nil || draftCodexServePath == model.preferences.serveCodexPath)
                }
                if let draft = draftCodexServePath,
                    let problem = ServeSettings.problem(with: draft, fileExtension: ServeSettings.codexExtension)
                {
                    Text(problem)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
                Label {
                    Text(model.codexServeStatus.message(showingAccount: !model.preferences.blurAccountNames))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: Self.icon(for: model.codexServeStatus))
                        .foregroundStyle(Self.tint(for: model.codexServeStatus))
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
                Text("The other user copies this file into its own CODEX_HOME as auth.json before each run, and skips a run when the token has under 12 hours left.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var codexServePathBinding: Binding<String> {
        Binding(
            get: { draftCodexServePath ?? model.preferences.serveCodexPath },
            set: { draftCodexServePath = $0 })
    }

    private func applyCodexServePath() {
        guard let draft = draftCodexServePath?.trimmingCharacters(in: .whitespacesAndNewlines),
            ServeSettings.problem(with: draft, fileExtension: ServeSettings.codexExtension) == nil
        else { return }
        model.preferences.serveCodexPath = draft
        draftCodexServePath = nil
    }

    private static func icon(for status: ServeStatus) -> String {
        switch status {
        case .serving: "checkmark.circle.fill"
        case .failed, .foreignFile: "exclamationmark.triangle.fill"
        case .pausedNoToken, .pausedNoActiveAccount, .pausedNoActiveCodexAccount, .pausedCodexExpiring: "pause.circle"
        case .off: "circle"
        }
    }

    private static func tint(for status: ServeStatus) -> AnyShapeStyle {
        switch status {
        case .serving: AnyShapeStyle(.green)
        case .failed, .foreignFile: AnyShapeStyle(.orange)
        default: AnyShapeStyle(.secondary)
        }
    }

    private var servePathBinding: Binding<String> {
        Binding(
            get: { draftServePath ?? model.preferences.serveLocalUserPath },
            set: { draftServePath = $0 })
    }

    private func applyServePath() {
        guard let draft = draftServePath?.trimmingCharacters(in: .whitespacesAndNewlines),
            ServeSettings.problem(with: draft) == nil
        else { return }
        model.preferences.serveLocalUserPath = draft
        draftServePath = nil
    }

    private var serveSetupNotes: some View {
        let folder = (model.preferences.serveLocalUserPath as NSString).deletingLastPathComponent
        return VStack(alignment: .leading, spacing: 4) {
            Text("1. Once, as an admin, create the folder and a group both users share:")
            Text(
                "sudo dseditgroup -o create compassauth\nsudo dseditgroup -o edit -a \(NSUserName()) -t user compassauth\nsudo dseditgroup -o edit -a compass -t user compassauth\nsudo mkdir -p \(folder)\nsudo chown \(NSUserName()):compassauth \(folder)\nsudo chmod 750 \(folder)"
            )
            .font(.system(size: 9, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            Text("2. For each Claude account, run `claude setup-token` signed in as it, then choose Set Compass Token… from the account's menu and paste the token.")
            Text("3. The other user reads the file into CLAUDE_CODE_OAUTH_TOKEN. The file is removed when the active account has no token, so that user pauses instead of using the wrong account.")
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: title)
            Card { content() }
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title).font(.system(size: 12))
            Spacer()
            control()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func toggle(_ title: String, isOn: Binding<Bool>) -> some View {
        row(title) {
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }

    private var tokenOverrideMessage: String {
        var parts: [String] = []
        let sources = model.claudeTokenOverrideSources
        if !sources.isEmpty {
            var text = "CLAUDE_CODE_OAUTH_TOKEN is set in \(sources.joined(separator: " and ")). Claude sessions started with it run on that token's account, which no switch changes; with auto swap and Live Handoff on, Vibecom moves them to your active account after a turn. Remove it to stop new sessions picking it up."
            if sources.contains(where: { $0.hasPrefix("the tmux") }) {
                text += " For tmux: \(ClaudeTokenOverride.tmuxFix)"
            }
            parts.append(text)
        }
        let stranded = model.strandedTokenSessions
        if stranded > 0 {
            parts.append("\(stranded) running Claude session\(stranded == 1 ? " uses" : "s use") the token under an older relay that can't drop it. To move \(stranded == 1 ? "it" : "each one"), exit it, run `unset CLAUDE_CODE_OAUTH_TOKEN` in that window, then `claude --continue`.")
        }
        return parts.joined(separator: " ")
    }

    private var launchAtLogin: Binding<Bool> {
        Binding(
            get: { model.preferences.launchAtLogin },
            set: { enabled in
                model.preferences.launchAtLogin = enabled
                // Only a bundled app can register; a `swift run` build cannot.
                guard Bundle.main.bundleIdentifier != nil else { return }
                do {
                    if enabled {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    model.preferences.launchAtLogin = !enabled
                }
            })
    }
}
