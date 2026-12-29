import SwiftUI
import VibecomBarCore

struct AccountsView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TokensCard(
                summary: model.tokens, ticker: model.ticker, isCounting: model.isCountingTokens,
                standing: model.vibecomStanding) { model.page = .insights }

            GeminiUsageCard(summary: model.tokens)

            if let failure = model.switchFailure {
                SwitchFailureBanner(message: failure) { model.dismissSwitchFailure() }
            }

            if let warning = model.creditBurnWarning {
                SwitchFailureBanner(message: warning) { model.dismissCreditBurnWarning() }
            }
            if let notice = model.creditBlockNotice {
                SwitchFailureBanner(message: notice) {}
            }

            if let result = model.limitResetResult {
                SwitchFailureBanner(message: result.message, isWarning: result.failed) {
                    model.dismissLimitResetResult()
                }
            }

            if model.hasAccounts {
                ForEach(Provider.allCases) { provider in
                    let statuses = model.statuses(for: provider)
                    if !statuses.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                ProviderMark(provider: provider, size: 17)
                                Text(provider.displayName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(statuses.count)")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 3)
                            Card {
                                ForEach(Array(statuses.enumerated()), id: \.element.id) { index, status in
                                    if index > 0 { Divider().padding(.leading, 40) }
                                    AccountRow(status: status, model: model)
                                }
                            }
                        }
                    }
                }
            } else {
                EmptyState(model: model)
            }
        }
    }
}

private struct AccountRow: View {
    @Environment(\.brand) private var brand
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let status: AccountStatus
    let model: AppModel

    @State private var isHovering = false
    @State private var isRenaming = false
    @State private var draftName = ""
    @State private var pendingReset: LimitReset?

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            UsageRing(fraction: status.headline?.usedFraction, isActive: status.isActive)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                titleRow
                subtitle
                if let error = status.error, error == .needsLogin || error == .cannotReadUsage {
                    signInPrompt(error)
                }
                VStack(spacing: 2) {
                    ForEach(status.snapshot?.windows ?? []) { window in
                        WindowRow(window: window)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(isHovering ? 0.03 : 0))
        .contentShape(Rectangle())
        .onHover { hovering in
            if reduceMotion {
                isHovering = hovering
            } else {
                withAnimation(Motion.feedback) { isHovering = hovering }
            }
        }
        .contextMenu { menu }
        .alert(
            pendingReset.map { "Use a \($0.shortName) on \(status.account.label)?" } ?? "",
            isPresented: Binding(
                get: { pendingReset != nil }, set: { if !$0 { pendingReset = nil } })
        ) {
            Button("Cancel", role: .cancel) { pendingReset = nil }
            Button("Use Reset") {
                if let reset = pendingReset {
                    Task { await model.useLimitReset(reset, on: status) }
                }
                pendingReset = nil
            }
        } message: {
            if let reset = pendingReset {
                Text(Self.confirmation(reset, status: status))
            }
        }
    }

    /// One button per account: how many resets it holds, and a menu to use one.
    private func resetMenu(_ resets: [LimitReset]) -> some View {
        let total = resets.reduce(0) { $0 + $1.remaining }
        return Menu {
            ForEach(resets) { reset in
                Button(Self.menuTitle(reset)) { pendingReset = reset }
            }
            if resets.contains(where: { $0.kind == .full }) {
                Divider()
                Toggle(
                    "Use a full reset automatically when every \(status.account.provider.displayName) account is spent",
                    isOn: Binding(
                        get: { model.isAutoResetOn(for: status) },
                        set: { model.setAutoReset($0, for: status) }))
            }
        } label: {
            if model.resettingAccountID == status.id {
                ProgressView().controlSize(.mini)
            } else {
                Pill(
                    text: total == 1 ? "1 reset" : "\(total) resets",
                    systemImage: "arrow.counterclockwise", tint: Color(brand.accent))
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.resettingAccountID != nil)
        .help("Use a one-time reset to refill this account's limits now")
        .accessibilityLabel("\(total) limit reset\(total == 1 ? "" : "s") for \(status.account.label)")
    }

    static func menuTitle(_ reset: LimitReset) -> String {
        var parts = [reset.title]
        if reset.remaining > 1 { parts.append("\(reset.remaining) left") }
        if let expires = reset.expiresAt {
            parts.append("use by \(expires.formatted(.dateTime.month(.abbreviated).day()))")
        }
        if !reset.usableNow { parts.append("not yet usable") }
        return parts.joined(separator: " · ")
    }

    static func confirmation(_ reset: LimitReset, status: AccountStatus) -> String {
        var lines = [reset.effect(for: status.account.provider)]
        if let weekly = status.snapshot?.windows.first(where: { $0.kind == .weekly }) {
            var line = "Weekly is at \(UsageFormatter.percent(weekly.usedFraction))"
            if let resetsAt = weekly.resetsAt {
                line += " and resets on its own in \(UsageFormatter.countdown(to: resetsAt, from: Date()))"
            }
            lines.append(line + ".")
        }
        if !reset.usableNow {
            lines.append("The provider says it can't be used yet; if so, it is kept.")
        }
        lines.append("This uses the reset and can't be undone.")
        return lines.joined(separator: " ")
    }

    private var titleRow: some View {
        HStack(spacing: 6) {
            if isRenaming {
                TextField("Name", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit {
                        isRenaming = false
                        Task { await model.rename(status, to: draftName) }
                    }
                    .onExitCommand { isRenaming = false }
            } else {
                AccountIdentityText(
                    value: status.account.label,
                    isBlurred: model.preferences.blurAccountNames)
                    .font(.system(size: 12, weight: .semibold))
            }

            Spacer(minLength: 4)

            if let resets = status.snapshot?.limitResets, !resets.isEmpty {
                resetMenu(resets)
            }

            if status.isActive {
                HStack(spacing: 4) {
                    Circle().fill(Color(brand.signal)).frame(width: 5, height: 5)
                    Text("Active")
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            } else if model.switchingAccountID == status.id {
                ProgressView()
                    .controlSize(.mini)
                    .help("Switching \(status.account.provider.displayName) to this account…")
            } else {
                Button("Use") { Task { await model.activate(status) } }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .semibold))
                    .disabled(model.switchingAccountID != nil)
                    .help("Make this the account \(status.account.provider.displayName) uses next")
            }
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        let parts = [planName, UsageFormatter.resetLine(for: status, now: Date()), staleNote].compactMap { $0 }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.system(size: 11))
                .foregroundStyle(isSpent ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .lineLimit(1)
        } else if status.snapshot == nil, status.error == nil {
            Text("Reading usage…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private var isSpent: Bool { status.snapshot?.windows.contains(where: \.isExhausted) ?? false }

    private var staleNote: String? {
        guard let error = status.error,
            error == .rateLimited || error == .unreachable || error == .awaitingCLIRenewal
        else { return nil }
        return error.message
    }

    private var planName: String? {
        guard let plan = status.account.identity.plan ?? status.snapshot?.plan else { return nil }
        let cleaned =
            plan
            .replacingOccurrences(of: "claude_", with: "")
            .replacingOccurrences(of: "default_", with: "")
            .replacingOccurrences(of: "_", with: " ")
        return cleaned.prefix(1).uppercased() + cleaned.dropFirst()
    }

    private func signInPrompt(_ error: AccountError) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
            Text(error.message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Button("Sign in…") {
                model.startGuidedSignIn(for: status.account.provider)
                model.page = .addAccount
            }
            .buttonStyle(.link)
            .font(.system(size: 11))
        }
    }

    @ViewBuilder
    private var menu: some View {
        if !status.isActive {
            Button("Use This Account") { Task { await model.activate(status) } }
                .disabled(model.switchingAccountID != nil)
        }
        Button("Rename…") {
            draftName = status.account.label
            isRenaming = true
        }
        Divider()
        Button("Remove", role: .destructive) { Task { await model.remove(status) } }
    }
}

/// Why the last switch did not happen, kept on screen until dismissed.
private struct SwitchFailureBanner: View {
    let message: String
    var isWarning = true
    let dismiss: () -> Void

    var body: some View {
        Card {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(isWarning ? .orange : .green)
                    .padding(.top, 1)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One limit: its name, how much is spent, and when it comes back.
private struct WindowRow: View {
    @Environment(\.brand) private var brand
    let window: UsageWindow

    var body: some View {
        HStack(spacing: 6) {
            Text(window.label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
                .lineLimit(1)

            UsageBar(fraction: window.usedFraction)

            Text(UsageFormatter.percent(window.usedFraction))
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(
                    window.usedFraction >= 0.8
                        ? Style.usageColor(window.usedFraction, accent: Color(brand.accent))
                        : .primary
                )
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: UsageFormatter.percentColumnWidth, alignment: .trailing)

            Group {
                if let resetsAt = window.resetsAt {
                    Text(UsageFormatter.countdown(to: resetsAt, from: Date()))
                        .help("Resets \(UsageFormatter.resetDescription(at: resetsAt, from: Date()))")
                } else {
                    Text("—")
                }
            }
            .font(.system(size: 10))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
            .frame(width: 38, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(window.label), \(UsageFormatter.percent(window.usedFraction)) used"
                + (window.resetsAt.map { ", resets in \(UsageFormatter.countdown(to: $0, from: Date()))" } ?? "")
        )
    }
}

private struct EmptyState: View {
    let model: AppModel

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text("Add your accounts")
                    .font(.system(size: 13, weight: .semibold))
                Text(
                    "Add each Claude and Codex account once. Vibecom keeps their logins in Keychain and reads Gemini in Pi from your existing Pi login."
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Button("Add Account…") { model.page = .addAccount }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
