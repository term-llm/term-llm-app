import AppKit
import SwiftUI
import TermLLMMacKit

/// The same provider picker serves first-run setup and Providers settings.
/// All inspection, authentication, and configuration work belongs to the model.
@MainActor
struct MacOnboardingView: View {
    @ObservedObject var model: MacOnboardingModel
    let onRemote: () -> Void
    let onDemo: () -> Void
    let onLeave: () -> Void
    let onDiagnostics: () -> Void

    private static let providerDocs = URL(string: "https://term-llm.com/reference/provider-setup-details/")!
    private static let claudeDocs = URL(string: "https://code.claude.com/docs/en/quickstart")!
    private static let antigravityDocs = URL(string: "https://antigravity.google/docs/cli")!

    var body: some View {
        Group {
            switch model.stage {
            case .welcome:
                if model.isSettings {
                    settingsWelcome
                } else {
                    welcome
                }
            case .loading:
                progress(model.isSettings ? "Checking Providers" : "Preparing This Mac",
                         detail: "Checking the local term-llm service and available providers.", id: "loading")
            case .providers:
                providers
            case .recover:
                recovery
            case .starting:
                progress(isEditingExistingProviders ? "Saving Providers" : "Starting the Local Service",
                         detail: "This may take a moment.", id: "starting")
            case .opening:
                progress("Opening term-llm", detail: "Connecting to the local service.", id: "opening")
            case .complete:
                complete
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var welcome: some View {
        VStack(spacing: 30) {
            VStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 92, height: 92)
                    .accessibilityHidden(true)
                title("Welcome to term-llm", id: "welcome")
                Text("Set up a local service for your AI providers, connect to a server you already use, or explore the app with a demo.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 510)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                welcomeOption("Set Up on This Mac", icon: "desktopcomputer",
                              detail: "Run the local service and choose which AI providers to use.",
                              id: "setup", primary: true, action: model.begin)
                welcomeOption("Connect to a Server", icon: "server.rack",
                              detail: "Use an existing term-llm server over the network.",
                              id: "remote", action: onRemote)
                welcomeOption("Try Demo", icon: "play.rectangle",
                              detail: "Explore with scripted replies. No account or server needed.",
                              id: "demo", action: onDemo)
            }
            Button("Not Now", action: onLeave)
                .accessibilityIdentifier("mac.onboarding.later")
        }
        .frame(maxWidth: 880)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func welcomeOption(_ label: String, icon: String, detail: String, id: String,
                               primary: Bool = false, action: @escaping () -> Void) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(primary ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            Text(detail)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 42)
            if primary {
                Button(label, action: action)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("mac.onboarding.\(id)")
            } else {
                Button(label, action: action)
                    .accessibilityIdentifier("mac.onboarding.\(id)")
            }
        }
        .controlSize(.large)
        .padding(16)
        .background(primary ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(primary ? Color.accentColor.opacity(0.24) : Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var settingsWelcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            title("Providers", id: "providers")
            Text("Set up the local service before choosing which AI providers to use on this Mac.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 12) {
                Button("Cancel", action: onLeave)
                    .accessibilityIdentifier("mac.onboarding.later")
                Button("Set Up on This Mac", action: model.begin)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("mac.onboarding.setup")
            }
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var providers: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if !model.isSettings {
                    Text("LOCAL SETUP")
                        .font(.caption.weight(.semibold))
                        .tracking(1.4)
                        .foregroundStyle(Color.accentColor)
                }
                title(model.isSettings ? "Providers" : "Choose Your Providers", id: "providers")
                Text(isEditingExistingProviders
                     ? "Add providers or change the default for new chats. Existing providers stay enabled."
                     : "Connect one provider or several. Pick a default for new chats, and switch models in Chat.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !isEditingExistingProviders {
                    Text("These are four ways to get started. Add more in Settings → Providers. Local chat history stays on this Mac; messages go to the provider you choose.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 24)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    notices
                    if let authProvider = model.authProvider {
                        authDetails(providerID: authProvider)
                    }
                    providerList
                    defaultRow
                        .disabled(providerControlsLocked)
                    if !isEditingExistingProviders {
                        loginRow
                            .disabled(providerControlsLocked)
                    }
                }
                .padding(.horizontal, 32)
                .padding(.bottom, 14)
            }
            Divider()
            providerFooter
        }
        .frame(maxWidth: 960)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var providerList: some View {
        VStack(spacing: 0) {
            ForEach(Provider.allCases) { provider in
                if provider != Provider.allCases.first {
                    Divider().padding(.horizontal, 14)
                }
                providerRow(provider)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .disabled(providerControlsLocked)
    }

    private func providerRow(_ provider: Provider) -> some View {
        let status = status(for: provider)
        let isAlreadyEnabled = isEditingExistingProviders && status?.enabled == true
        let detail = provider.detail(for: status)
        return HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { model.selection.contains(provider.rawValue) }, set: { selected in
                guard model.selection.contains(provider.rawValue) != selected else { return }
                model.toggleProvider(provider.rawValue)
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(provider.name)
                        .fontWeight(.medium)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel(provider.name)
            .accessibilityHint(detail)
            .accessibilityIdentifier("mac.onboarding.provider.\(provider.rawValue)")
            .disabled(!provider.isUsable(status) || isAlreadyEnabled)

            Spacer(minLength: 10)
            if status?.state == .needsSignIn && provider.supportsBrowserSignIn {
                Button("Sign In…") { model.signIn(provider.rawValue) }
                    .accessibilityLabel("Sign in to \(provider.name)")
                    .accessibilityIdentifier("mac.onboarding.signIn.\(provider.rawValue)")
            } else if let installHelp = provider.installHelp,
                      status?.state == .missing || status?.state == .needsSignIn {
                Link(status?.state == .missing ? "Install Guide" : "Sign-In Guide", destination: installHelp)
                    .accessibilityLabel("\(provider.name) \(status?.state == .missing ? "install guide" : "sign-in guide")")
                    .accessibilityIdentifier("mac.onboarding.guide.\(provider.rawValue)")
            } else if isAlreadyEnabled {
                Text("Enabled")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var defaultOptions: [Provider] {
        Provider.allCases.filter {
            model.selection.contains($0.rawValue) && $0.isUsable(status(for: $0))
        }
    }

    private var defaultRow: some View {
        let options = defaultOptions
        let choice = options.first { $0.rawValue == model.defaultProvider }?.name
            ?? (model.defaultProvider != nil && isEditingExistingProviders ? "Keep Current Default" : "Choose a Provider")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Default Provider").fontWeight(.medium)
                Text(options.isEmpty ? "Select an available provider to choose a default." : "You can still use your other selected providers.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Menu(choice) {
                ForEach(options) { provider in
                    Button {
                        model.chooseDefault(provider.rawValue)
                    } label: {
                        if provider.rawValue == model.defaultProvider {
                            Label(provider.name, systemImage: "checkmark")
                        } else {
                            Text(provider.name)
                        }
                    }
                    .accessibilityIdentifier("mac.onboarding.default.\(provider.rawValue)")
                }
            }
            .fixedSize()
            .disabled(options.isEmpty)
            .accessibilityLabel("Default provider")
            .accessibilityValue(choice)
            .accessibilityIdentifier("mac.onboarding.default")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var loginRow: some View {
        Toggle(isOn: $model.startAtLogin) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Start the local service at login").fontWeight(.medium)
                Text("Runs in the background without opening the term-llm app.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .accessibilityIdentifier("mac.onboarding.login")
        .padding(.horizontal, 14)
    }

    private var providerFooter: some View {
        HStack(spacing: 12) {
            Button(model.isSettings ? "Cancel" : "Not Now", action: onLeave)
                .accessibilityIdentifier("mac.onboarding.later")
            Link("Provider Help", destination: Self.providerDocs)
                .accessibilityIdentifier("mac.onboarding.docs")
            Spacer()
            Button("Check Again", action: model.reload)
                .disabled(providerControlsLocked)
                .accessibilityIdentifier("mac.onboarding.checkAgain")
            Button(isEditingExistingProviders ? "Save Changes" : "Start & Open term-llm", action: model.finish)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canFinish || providerControlsLocked)
                .accessibilityIdentifier("mac.onboarding.start")
        }
        .controlSize(.large)
        .padding(.horizontal, 32)
        .padding(.vertical, 14)
    }

    private func authDetails(providerID: String) -> some View {
        let name = Provider(rawValue: providerID)?.name ?? "Provider"
        return VStack(alignment: .leading, spacing: 10) {
            Label("Sign in to \(name)", systemImage: "person.crop.circle.badge.checkmark")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("mac.onboarding.auth")
            if let code = model.authCode {
                Text("Open the browser, enter this one-time code, and finish signing in. Then return here.")
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Text(verbatim: code)
                        .font(.title3.monospaced().weight(.semibold))
                        .accessibilityLabel("One-time code: \(code)")
                        .accessibilityIdentifier("mac.onboarding.authCode")
                        .privacySensitive()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.background, in: RoundedRectangle(cornerRadius: 5))
                    Button("Copy Code") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        if pasteboard.setString(code, forType: .string) {
                            AccessibilityNotification.Announcement("Code copied").post()
                        }
                    }
                    .accessibilityIdentifier("mac.onboarding.copyCode")
                }
            } else if model.authURL != nil {
                Text("Finish signing in in your browser, then return here.")
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(model.authURL == nil ? "Preparing sign-in…" : "Waiting for sign-in…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel Sign-In", action: model.cancelAuth)
                    .accessibilityIdentifier("mac.onboarding.cancelAuth")
                if let url = model.authURL {
                    BrowserButton(url: url)
                }
            }
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var recovery: some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            title(model.isSettings ? "Couldn’t Update Providers" : "Local Setup Needs Attention", id: "recover")
            VStack(alignment: .leading, spacing: 8) {
                notices
                if model.configCommitted {
                    Text("Your provider choices are saved. You can retry without choosing them again.")
                        .foregroundStyle(.secondary)
                } else if model.error == nil && model.message == nil {
                    Text("Try again, or open Diagnostics for more information.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 480)
            HStack(spacing: 12) {
                Button(model.isSettings ? "Close" : "Not Now", action: onLeave)
                    .accessibilityIdentifier("mac.onboarding.later")
                Button("Diagnostics…", action: onDiagnostics)
                    .accessibilityIdentifier("mac.onboarding.diagnostics")
                Button("Retry", action: model.retry)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("mac.onboarding.retry")
            }
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func progress(_ label: String, detail: String, id: String) -> some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large).accessibilityLabel(label)
            title(label, id: id)
            Text(verbatim: model.message ?? detail)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var complete: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 42))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            title(model.isSettings ? "Providers Saved" : "You’re Ready to Chat", id: "complete")
            notices.frame(maxWidth: 480)
            Button("Done", action: onLeave)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .accessibilityIdentifier("mac.onboarding.done")
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var notices: some View {
        if let error = model.error {
            Label {
                Text(verbatim: error)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .accessibilityIdentifier("mac.onboarding.error")
        }
        if let message = model.message, message != model.error {
            Text(verbatim: message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("mac.onboarding.message")
        }
    }

    private func title(_ value: String, id: String) -> some View {
        Text(value)
            .font(.largeTitle.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("mac.onboarding.\(id)")
    }

    private func status(for provider: Provider) -> ProviderSetupStatus? {
        model.report?.providers.first { $0.id == provider.rawValue }
    }

    private var isEditingExistingProviders: Bool {
        model.isSettings && model.report?.configState == .existing
    }

    private var providerControlsLocked: Bool {
        (model.configCommitted && !isEditingExistingProviders) || model.authProvider != nil
    }

    private struct BrowserButton: View {
        @Environment(\.openURL) private var openURL
        let url: URL

        var body: some View {
            Button("Open Browser") { openURL(url) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("mac.onboarding.openBrowser")
        }
    }

    private enum Provider: String, CaseIterable, Identifiable {
        case claude = "claude-bin"
        case antigravity = "agy-bin"
        case chatgpt, grok

        var id: String { rawValue }

        var name: String {
            switch self {
            case .claude: "Claude Code"
            case .antigravity: "Antigravity"
            case .chatgpt: "ChatGPT / Codex"
            case .grok: "Grok"
            }
        }

        var supportsBrowserSignIn: Bool { self == .chatgpt || self == .grok }

        @MainActor var installHelp: URL? {
            switch self {
            case .claude: MacOnboardingView.claudeDocs
            case .antigravity: MacOnboardingView.antigravityDocs
            case .chatgpt, .grok: nil
            }
        }

        func isUsable(_ status: ProviderSetupStatus?) -> Bool {
            status?.state == .credentialsFound || (self == .claude && status?.state == .installed)
        }

        func detail(for status: ProviderSetupStatus?) -> String {
            switch status?.state {
            case .missing:
                switch self {
                case .claude: "Not installed. Install Claude Code and sign in from Terminal."
                case .antigravity: "Not installed. Install the Antigravity CLI and sign in from Terminal."
                case .chatgpt, .grok: "No sign-in credentials found on this Mac."
                }
            case .installed:
                "Installed. Sign-in has not been verified."
            case .credentialsFound:
                status?.reason ?? "Local sign-in credentials found."
            case .needsSignIn:
                if supportsBrowserSignIn {
                    status?.reason ?? "Sign in to use this provider."
                } else {
                    self == .antigravity ? "Sign in using the Antigravity CLI, then select Check Again."
                        : "Sign in using Claude Code, then select Check Again."
                }
            case .unavailable:
                status?.reason ?? "Unavailable on this Mac."
            case nil:
                "No status reported. Select Check Again to refresh."
            }
        }
    }
}
