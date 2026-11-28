import SwiftUI
import TermLLMMacKit

enum MacFirstRunPolicy {
    static func shouldShow(isFixture: Bool, dismissed: Bool, inProgress: Bool, hasConnections: Bool,
                           hasRemoteConnections: Bool, hasCatalogError: Bool, declinedLocal: Bool,
                           hasLocalInstallation: Bool) -> Bool {
        guard !isFixture, !dismissed, !hasCatalogError, !declinedLocal, !hasRemoteConnections else { return false }
        return inProgress || (!hasConnections && !hasLocalInstallation)
    }
}

/// The welcome screen belongs to the client window, not a second app or Chat.
struct MacFirstRunView: View {
    let model: CompanionModel?
    let onSetUp: () -> Void
    let onRemote: () -> Void
    let onDismiss: () -> Void
    let clearError: () -> Void
    let onLocalService: () -> Void
    let handoffError: String?
    let openingChat: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 30) {
                header
                if let model {
                    MacFirstRunSetup(model: model, handoffError: handoffError, openingChat: openingChat,
                                     clearError: clearError, onLocalService: onLocalService)
                } else {
                    welcomeActions
                }
                HStack(spacing: 16) {
                    Button("Connect to a server…", action: onRemote)
                        .accessibilityIdentifier("mac.onboarding.remote")
                    Text("·").accessibilityHidden(true)
                    Button("Not Now", action: onDismiss)
                        .accessibilityIdentifier("mac.onboarding.skip")
                }
                .buttonStyle(.link)
                .disabled(model?.busy == true || openingChat)
            }
            .frame(maxWidth: 496)
            .padding(.horizontal, 36)
            .padding(.vertical, 42)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Color(nsColor: .windowBackgroundColor)
                .overlay(alignment: .top) {
                    RadialGradient(colors: [.blue.opacity(0.14), .clear], center: .top,
                                   startRadius: 10, endRadius: 370)
                }
                .ignoresSafeArea()
        }
        .accessibilityIdentifier("mac.onboarding")
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(.linearGradient(colors: [.indigo, .blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 20))
                .accessibilityHidden(true)
            Text("Welcome to term-llm")
                .font(.system(size: 34, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Run term-llm on this Mac and chat with the model you choose.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var welcomeActions: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("This Mac", systemImage: "desktopcomputer")
                .font(.title3.weight(.semibold))
            Text("Install the signed term-llm runtime, choose a model provider, then open your first chat. Your chat history is stored on this Mac.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Set up on this Mac", action: onSetUp)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("mac.onboarding.setUp")
        }
        .modifier(OnboardingCard())
    }
}

private struct OnboardingCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
            .background(.background, in: RoundedRectangle(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.09)) }
    }
}

private struct MacFirstRunSetup: View {
    @ObservedObject var model: CompanionModel
    let handoffError: String?
    let openingChat: Bool
    let clearError: () -> Void
    let onLocalService: () -> Void
    @State private var setup = LocalProviderSetup()

    private var waiting: Bool { model.busy || openingChat || model.lastRefresh == .distantPast }
    private var cliReady: Bool { model.isManaged && model.controller != nil }
    private var hasService: Bool { model.status?.installed == true }
    private var hasError: Bool { !waiting && (handoffError != nil || model.actionError != nil || model.selectionError != nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if waiting {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(openingChat ? "Opening Chat…" : (model.lastAction ?? "Setting up term-llm…"))
                        .font(.headline)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("mac.onboarding.progress")
                Text("You won’t need to enter a local address or sign-in token.")
                    .foregroundStyle(.secondary)
            } else if cliReady {
                if !hasService && !model.onboardingProviderSaved {
                    providerForm
                } else {
                    Label("Your local service", systemImage: "desktopcomputer").font(.title3.weight(.semibold))
                    Text("Open the authenticated Chat workspace for This Mac.").foregroundStyle(.secondary)
                }
                Button(hasService && model.status?.running == true ? "Open Chat" : "Start service & open Chat") {
                    clearError()
                    model.startFromOnboarding(provider: setup)
                    setup.apiKey = ""
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!hasService && !model.onboardingProviderSaved && !setup.isValid)
                .accessibilityIdentifier("mac.onboarding.start")
                if !hasService && model.onboardingProviderSaved {
                    Button("Choose a different provider") { model.resetOnboardingProvider() }
                        .buttonStyle(.link)
                }
            } else {
                Text("Install the signed runtime").font(.title3.weight(.semibold))
                Text("term-llm downloads and verifies the official release before running it.")
                    .foregroundStyle(.secondary)
                Button("Download and install") { clearError(); model.setUpCLI() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("mac.onboarding.retryInstall")
            }
            if hasError, let error = handoffError ?? model.actionError ?? model.selectionError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("mac.onboarding.error")
                Button("Open Local Service…", action: onLocalService).buttonStyle(.link)
            }
        }
        .modifier(OnboardingCard())
    }

    private var providerForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Choose a model provider", systemImage: "sparkles").font(.title3.weight(.semibold))
            Picker("Provider", selection: $setup.provider) {
                ForEach(LocalProviderSetup.Provider.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("mac.onboarding.provider")
            .onChange(of: setup.provider) { _, _ in setup.apiKey = "" }
            if setup.provider == .compatible {
                Text("Base URL").font(.subheadline.weight(.medium))
                TextField("Base URL", text: $setup.baseURL, prompt: Text("http://127.0.0.1:11434/v1"))
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("mac.onboarding.baseURL")
                Text("Model ID").font(.subheadline.weight(.medium))
                TextField("Model ID", text: $setup.model, prompt: Text("Model name from your provider"))
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("mac.onboarding.model")
            }
            if setup.provider != .existing {
                Text("API key").font(.subheadline.weight(.medium))
                SecureField("API key", text: $setup.apiKey,
                            prompt: Text(setup.provider == .compatible ? "Optional for local endpoints" : "Required"))
                    .accessibilityIdentifier("mac.onboarding.apiKey")
                Text("Your key is stored in a private file. Messages are sent to the provider you choose.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Keep the provider and credentials configured in term-llm. No provider settings will change.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
