import SwiftUI
import VibecomBarCore

struct AddAccountView: View {
    let model: AppModel

    fileprivate enum AddableProvider: String, CaseIterable, Identifiable {
        case claude, codex, gemini
        var id: String { rawValue }
        var title: String {
            switch self {
            case .claude: "Claude Code"
            case .codex: "Codex"
            case .gemini: "Gemini"
            }
        }
        var coreProvider: Provider { self == .claude ? .claude : .codex }
    }

    @State private var provider: AddableProvider = .claude

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Provider", selection: $provider) {
                ForEach(AddableProvider.allCases) { provider in
                    Text(provider.title).tag(provider)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if provider == .gemini {
                GeminiAccountSetup(summary: model.tokens)
            } else if case .waiting(let waitingFor) = model.signInState {
                waiting(for: waitingFor)
            } else {
                options
            }

            if case .failed(let message) = model.signInState {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var options: some View {
        Card {
            option(
                symbol: "person.badge.plus",
                title: "Sign in to another account",
                detail: "Opens Terminal and signs in separately, so the account you're using now stays signed in."
            ) {
                Button("Sign In…") { model.startGuidedSignIn(for: provider.coreProvider) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            Divider().padding(.leading, 40)
            option(
                symbol: "square.and.arrow.down",
                title: "Add the signed-in account",
                detail: "Saves whoever \(provider.title) is signed in as right now."
            ) {
                Button("Add") { Task { await model.captureActiveLogin(for: provider.coreProvider) } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func option<Action: View>(
        symbol: String, title: String, detail: String, @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                action().padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
    }

    private func waiting(for provider: Provider) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for \(provider.displayName) sign-in…")
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(
                    provider == .claude
                        ? "Finish the login in Terminal and your browser. The account appears here as soon as it's done."
                        : "Approve the login in your browser. The account appears here as soon as it's done."
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Button("Cancel") { model.cancelSignIn() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct GeminiAccountSetup: View {
    let summary: TokenSummary?
    @State private var isConnected = Self.hasPiGeminiLogin()

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 9) {
                Label(isConnected ? "Gemini in Pi is connected" : "Gemini login not found",
                      systemImage: isConnected ? "checkmark.circle.fill" : "person.crop.circle.badge.questionmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isConnected ? .primary : .secondary)
                Text(isConnected
                     ? "Vibecom reads Gemini token activity from your existing Pi sessions and keeps using Pi’s saved login."
                     : "Sign in to Google AI Ultra in Pi first. Vibecom will pick up the existing Pi login and local session usage.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    metric("TODAY", tokens: summary?.byTool[.gemini]?.tokens ?? 0)
                    metric("LAST 7 DAYS", tokens: summary?.week.tokens ?? 0)
                }
                Divider()
                Text("Google doesn’t expose quota percentage or reset time to Vibecom for this Pi login. Those values will show when Google provides an official usage feed.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Check Pi login again") { isConnected = Self.hasPiGeminiLogin() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(12)
        }
    }

    private func metric(_ title: String, tokens: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
            Text("\(UsageFormatter.tokens(tokens)) tokens").font(.system(size: 12, weight: .medium)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func hasPiGeminiLogin() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/auth.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = object["google-ai-ultra"] as? [String: Any]
        else { return false }
        return account["access"] != nil || account["refresh"] != nil
    }
}
