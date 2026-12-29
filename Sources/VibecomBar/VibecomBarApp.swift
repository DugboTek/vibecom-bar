import SwiftUI
import VibecomBarCore

@main
enum VibecomBarMain {
    @MainActor
    static func main() {
        // Rendering sample screenshots must remain possible while the bar runs.
        if Snapshot.isRequested {
            VibecomBarApp.main()
            return
        }

        do {
            let support = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VibecomBar", isDirectory: true)
            guard let lock = try SingleInstanceLock.acquire(
                at: support.appendingPathComponent("instance.lock")) else { return }
            // Acquire before SwiftUI creates the delegate and account model.
            withExtendedLifetime(lock) { VibecomBarApp.main() }
        } catch {
            FileHandle.standardError.write(Data("Vibecom Bar could not lock its instance: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}

struct VibecomBarApp: App {
    @NSApplicationDelegateAdaptor(StatusItemController.self) private var controller

    init() {
        // Clears a stuck "item removed" flag left by the earlier SwiftUI
        // menu bar scene, so the icon appears for anyone upgrading.
        MenuBarVisibility.restore()
        ExitTrace.install()
        Snapshot.runIfRequested()
    }

    var body: some Scene {
        // The menu bar item is created by the delegate; this scene exists only
        // because an App needs one, and never opens a window.
        Settings { EmptyView() }
    }
}

struct RootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: AppModel

    /// A scroll view has no height of its own, and a menu bar window sizes to
    /// its content, so the page is measured and the scroll view given that height.
    @State private var contentHeight: CGFloat = 120
    static let maxContentHeight: CGFloat = 520

    private var brand: BrandPalette { colorScheme == .dark ? .dark : .light }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)

            ScrollView {
                Group {
                    switch model.page {
                    case .accounts: AccountsView(model: model)
                    case .addAccount: AddAccountView(model: model)
                    case .settings: SettingsView(model: model)
                    case .insights: InsightsView(model: model)
                    }
                }
                .id(model.page)
                .transition(pageTransition)
                .padding(.horizontal, 10)
                .padding(.bottom, 2)
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                    })
            }
            .frame(height: min(contentHeight, Self.maxContentHeight))
            .scrollBounceBehavior(.basedOnSize)
            .onPreferenceChange(ContentHeightKey.self) { height in
                if height > 0 { contentHeight = height }
            }

            Divider().padding(.top, 6)
            footer
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
        }
        .frame(width: 356)
        .tint(Color(brand.accent))
        .environment(\.brand, brand)
        .environment(\.popoverIsShown, model.isPopoverShown)
        .animation(reduceMotion ? nil : Motion.state, value: model.page)
    }

    private var header: some View {
        HStack(spacing: 6) {
            if model.page == .accounts {
                Wordmark()
            } else {
                Button {
                    model.cancelSignIn()
                    navigate(to: .accounts)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        Text(model.page == .addAccount ? "Add Account" : model.page == .insights ? "Token usage" : "Settings")
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
                .buttonStyle(.plain)
                .help("Back to accounts")
            }

            Spacer()

            if model.isRefreshing {
                ProgressView().controlSize(.small).frame(width: 24, height: 24)
            } else {
                IconButton(systemImage: "arrow.clockwise", help: "Check limits now") {
                    Task { await model.refresh() }
                }
            }
            if model.page == .accounts {
                IconButton(systemImage: "gearshape", help: "Settings") { navigate(to: .settings) }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let lastUpdated = model.lastUpdated {
                Text("Limits updated \(UsageFormatter.relative(lastUpdated, from: Date()))")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if model.page == .accounts {
                Button { navigate(to: .addAccount) } label: {
                    Label("Add", systemImage: "plus")
                }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))
            }
            IconButton(systemImage: "power", help: "Quit vibecom") {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .move(edge: .trailing)),
            removal: .opacity.combined(with: .move(edge: .leading)))
    }

    private func navigate(to page: AppModel.Page) {
        if reduceMotion {
            model.page = page
        } else {
            withAnimation(Motion.state) { model.page = page }
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
