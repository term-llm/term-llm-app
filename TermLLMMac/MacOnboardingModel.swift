import AppKit
import Combine
import Foundation
import TermLLMMacKit

/// A conservative preflight before a verified core is available. The core
/// rechecks configuration and service ownership immediately before any write.
enum MacOnboardingEligibility {
    static func hasForeignInstallation(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let provisioner = CLIProvisioner(home: home)
        if exists(DeveloperModeStore(provisioner: provisioner).url) || exists(provisioner.managedBinary) { return true }
        let paths = [ProcessCommandRunner.defaultPATH, home.appendingPathComponent(".local/bin").path, environment["PATH"]]
            .compactMap { $0 }.joined(separator: ":").split(separator: ":")
        return paths.contains { path in
            path.hasPrefix("/") && exists(URL(fileURLWithPath: String(path)).appendingPathComponent("term-llm"))
        }
    }

    static func hasCoreSetup(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let external = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let roots = [external?.appendingPathComponent("term-llm"), home.appendingPathComponent(".config/term-llm")].compactMap { $0 }
        return roots.contains { root in
            ["config.yaml", "config.yml", "services/web/service.json", "services/hub/service.json"].contains {
                exists(root.appendingPathComponent($0))
            }
        } || ["com.term-llm.web.plist", "com.term-llm.hub.plist"].contains {
            exists(home.appendingPathComponent("Library/LaunchAgents").appendingPathComponent($0))
        }
    }

    static func exists(_ url: URL) -> Bool {
        var info = stat()
        // Unexpected filesystem failures aren't proof this is a clean install.
        return lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
    }
}

enum GuidedSetupError: LocalizedError {
    case busy, existing, notReady, unavailable

    var errorDescription: String? {
        switch self {
        case .busy: "Local Service is working on another change. Try again in a moment."
        case .existing: "There’s already a term-llm installation or service. Use Local Service to review it; setup won’t replace it."
        case .notReady: "The local service didn’t have the expected status. Check Local Service or try again."
        case .unavailable: "Local setup isn’t available in this window."
        }
    }
}

@MainActor
final class MacOnboardingModel: ObservableObject {
    enum Stage { case welcome, loading, providers, recover, starting, opening, complete }
    static let providerIDs = ["claude-bin", "agy-bin", "chatgpt", "grok"]
    static let dismissedKey = "mac.onboarding.dismissed.v1"
    static let committedKey = "mac.onboarding.configCommitted.v1"
    static let loginKey = "mac.onboarding.startAtLogin.v1"

    @Published private(set) var stage: Stage = .welcome
    @Published private(set) var report: ProviderSetupInspection?
    @Published private(set) var selection: Set<String> = []
    @Published private(set) var defaultProvider: String?
    @Published var startAtLogin = true
    @Published private(set) var message: String?
    @Published private(set) var error: String?
    @Published private(set) var configCommitted = false
    @Published private(set) var authProvider: String?
    @Published private(set) var authURL: URL?
    @Published private(set) var authCode: String?
    @Published private(set) var isSettings = false

    private let defaults: UserDefaults
    private let bridge: MacLocalServiceBridge
    private let home: URL
    private var client: ProviderOnboardingClient?
    private var binary: URL?
    private var work: Task<Void, Never>?
    private var authTask: Task<Void, Never>?
    private var pendingRefresh = false
    private var settingsWereChanged = false
    private var activeSession: UUID?
    @Published private(set) var isPresented = false

    init(defaults: UserDefaults = .standard, bridge: MacLocalServiceBridge = .shared,
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.defaults = defaults
        self.bridge = bridge
        self.home = home
        configCommitted = defaults.bool(forKey: Self.committedKey)
        startAtLogin = defaults.object(forKey: Self.loginKey) as? Bool ?? true
    }

    func presentFirstRun(hasConnections: Bool, declinedLocal: Bool, catalogError: Bool) {
        guard !isPresented, !catalogError, !declinedLocal else { return }
        if configCommitted, !defaults.bool(forKey: Self.dismissedKey) {
            // Configuration and selected credentials were committed on a previous
            // run. Don't rerun setup simply because the app didn't open Chat.
            isPresented = true
            begin()
        } else if !hasConnections, !defaults.bool(forKey: Self.dismissedKey),
                  !MacOnboardingEligibility.hasCoreSetup(home: home), !MacOnboardingEligibility.hasForeignInstallation(home: home) ||
                  MacOnboardingEligibility.exists(CLIProvisioner(home: home).manifestURL) {
            isPresented = true
        }
    }

    func presentSettings() {
        guard !isPresented, work == nil, authTask == nil else { return }
        isSettings = true
        isPresented = true
        stage = .welcome
        report = nil
        message = nil
        error = nil
        selection.removeAll()
        defaultProvider = nil
        settingsWereChanged = false
        let provisioner = CLIProvisioner(home: home)
        if configCommitted || MacOnboardingEligibility.exists(provisioner.manifestURL) {
            begin()
        }
    }

    var canFinish: Bool {
        guard stage == .providers, authProvider == nil, work == nil, let report else { return false }
        if report.configState == .existing {
            guard isSettings else { return false }
            return !pendingAdditions(in: report).isEmpty || pendingDefault(in: report) != nil
        }
        return report.configState == .missing && !selection.isEmpty && defaultProvider.map(selection.contains) == true
    }

    func begin() {
        guard work == nil else { return }
        stage = .loading
        message = "Preparing the signed term-llm runtime…"
        error = nil
        perform { [self] in
            guard let companion = bridge.onboardingCompanion() else { throw GuidedSetupError.unavailable }
            let binary = try await companion.prepareProviderSetup()
            self.binary = binary
            let client = ProviderOnboardingClient(executable: binary, environment: ProviderOnboardingClient.environment(home: home))
            self.client = client
            try await read(client)
            if configCommitted && !isSettings && report?.configState == .existing {
                stage = .recover
                message = "Your providers are saved. Finish starting the service and open Chat."
            }
        } onError: { [self] failure in
            stage = .recover
            message = nil
            if failure is ProviderOnboardingError {
                error = "This term-llm runtime doesn’t support guided setup yet. Update it in Local Service, then try again."
            } else {
                error = failure.localizedDescription
            }
        }
    }

    func reload() {
        guard work == nil, authTask == nil else { return }
        guard let client else { begin(); return }
        error = nil
        message = "Checking provider availability…"
        perform { [self] in try await read(client) } onError: { [self] failure in
            message = nil
            error = failure.localizedDescription
        }
    }

    private func read(_ client: ProviderOnboardingClient, newlySignedIn: String? = nil) async throws {
        let status = try await client.inspect()
        let initial = report == nil
        report = status
        if status.configState == .invalid {
            stage = .recover
            error = "The existing term-llm configuration couldn’t be read. It hasn’t been replaced. Review it before trying again."
            message = nil
            return
        }
        if status.configState == .existing && !isSettings && !configCommitted {
            stage = .recover
            message = nil
            error = "This Mac already has a term-llm configuration. It hasn’t been changed. Go to Settings → Providers to review it, or Local Service to use it."
            return
        }
        if initial || settingsWereChanged {
            selection = Set(status.providers.filter(\.enabled).map(\.id))
            defaultProvider = status.defaultProvider
            settingsWereChanged = false
        }
        let eligible = Set(status.providers.filter { Self.canSelect($0) || $0.enabled }.map(\.id))
        selection.formIntersection(eligible)
        if let id = newlySignedIn, status.providers.contains(where: { $0.id == id && Self.canSelect($0) }) {
            selection.insert(id)
        }
        if status.configState == .missing || defaultProvider.map(Self.providerIDs.contains) == true {
            if defaultProvider.map(selection.contains) != true {
                defaultProvider = Self.providerIDs.first(where: selection.contains)
            }
        }
        stage = .providers
        message = nil
    }

    static func canSelect(_ status: ProviderSetupStatus) -> Bool {
        status.state == .credentialsFound || (status.id == "claude-bin" && status.state == .installed)
    }

    func toggleProvider(_ id: String) {
        guard stage == .providers, work == nil, authTask == nil,
              let row = report?.providers.first(where: { $0.id == id }), Self.canSelect(row), !row.enabled else { return }
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        if defaultProvider == nil || defaultProvider == id && !selection.contains(id) {
            defaultProvider = Self.providerIDs.first(where: selection.contains)
        }
    }

    func chooseDefault(_ id: String) {
        guard selection.contains(id) else { return }
        defaultProvider = id
    }

    func signIn(_ id: String) {
        guard stage == .providers, work == nil, authTask == nil, let client,
              let kind = ProviderAuthProvider(rawValue: id),
              let row = report?.providers.first(where: { $0.id == id }), row.state == .needsSignIn else { return }
        error = nil
        message = nil
        authProvider = id
        let session = UUID()
        activeSession = session
        authTask = Task { [weak self] in
            guard let self else { return }
            var success = false
            do {
                for try await event in client.login(kind) {
                    guard activeSession == session, !Task.isCancelled else { break }
                    switch event {
                    case .deviceCode(let url, let complete, let code, _):
                        authURL = complete ?? url
                        authCode = code
                    case .browser(let url): authURL = url
                    case .success: success = true
                    case .error(let code): error = Self.authMessage(code)
                    }
                }
                if success, activeSession == session, !Task.isCancelled {
                    authCode = nil; authURL = nil
                    try await read(client, newlySignedIn: id)
                    if stage == .providers { message = "Sign-in saved. You can connect another provider or continue." }
                }
            } catch let failure where !Task.isCancelled && activeSession == session {
                self.error = success ? "Sign-in was saved, but status couldn’t be refreshed. Choose Check Again." : failure.localizedDescription
            } catch { }
            if activeSession == session { clearAuth() }
            authTask = nil
            if pendingRefresh { pendingRefresh = false; if isPresented { reload() } }
        }
    }

    func cancelAuth() {
        guard authTask != nil else { return }
        pendingRefresh = true
        authTask?.cancel()
        // Keep the operation admitted until the child cleanup completes.
        authURL = nil; authCode = nil
        message = "Cancelling sign-in…"
    }

    private func clearAuth() {
        activeSession = nil
        authProvider = nil
        authURL = nil
        authCode = nil
    }

    private func pendingAdditions(in report: ProviderSetupInspection) -> [String] {
        let enabled = Set(report.providers.filter(\.enabled).map(\.id))
        return Self.providerIDs.filter { selection.contains($0) && !enabled.contains($0) }
    }

    private func pendingDefault(in report: ProviderSetupInspection) -> String? {
        guard let defaultProvider, defaultProvider != report.defaultProvider,
              selection.contains(defaultProvider), report.providers.contains(where: {
                  $0.id == defaultProvider && Self.canSelect($0)
              }) else { return nil }
        return defaultProvider
    }

    func finish() {
        guard canFinish, let client, let report else { return }
        let mode: ProviderSetupRequest.Mode = report.configState == .missing ? .create : .update
        let defaultID = mode == .create ? defaultProvider : pendingDefault(in: report)
        let selected = mode == .create ? Self.providerIDs.filter { selection.contains($0) } : pendingAdditions(in: report)
        let request = ProviderSetupRequest(mode: mode, providers: selected, defaultProvider: defaultID)
        let login = startAtLogin
        stage = .starting
        message = "Saving your provider choices…"
        error = nil
        perform { [self] in
            let result = try await client.apply(request)
            guard result.ok else {
                stage = .providers
                error = Self.applyMessage(result.errorCode)
                message = nil
                return
            }
            if mode == .update {
                settingsWereChanged = true
                try await read(client)
                let refreshed: Bool
                if let binary, let companion = bridge.onboardingCompanion() {
                    message = "Applying provider settings to the local service…"
                    refreshed = await companion.reloadGuidedProviders(binary: binary)
                } else { refreshed = false }
                if stage == .providers {
                    message = refreshed ? "Provider settings saved. Use your new selection in Chat."
                        : "Provider settings saved. Restart the local service from Local Service when you’re ready to apply them."
                }
                return
            }
            // Journal the approved next step, not credentials or account data.
            defaults.set(login, forKey: Self.loginKey)
            defaults.set(true, forKey: Self.committedKey)
            configCommitted = true
            try await startAndOpen(atLogin: login)
        } onError: { [self] failure in
            stage = configCommitted ? .recover : .providers
            message = nil
            error = failure.localizedDescription
        }
    }

    func retry() {
        guard work == nil, authTask == nil else { return }
        guard configCommitted, binary != nil, report?.configState == .existing else { begin(); return }
        let login = startAtLogin
        error = nil
        perform { [self] in
            defaults.set(login, forKey: Self.loginKey)
            try await startAndOpen(atLogin: login)
        } onError: { [self] failure in
            stage = .recover
            message = nil
            error = failure.localizedDescription
        }
    }

    private func startAndOpen(atLogin: Bool) async throws {
        guard let binary, let companion = bridge.onboardingCompanion() else { throw GuidedSetupError.unavailable }
        stage = .starting
        message = "Starting the private local service…"
        try await companion.startGuidedService(binary: binary, atLogin: atLogin)
        stage = .opening
        message = "Signing in to This Mac…"
        companion.openChat { [weak self] message in self?.chatFailed(message) }
    }

    func chatFailed(_ reason: String) {
        guard isPresented, stage == .opening else { return }
        stage = .recover
        message = nil
        error = reason
    }

    func chatOpened() {
        guard isPresented, stage == .opening else { return }
        stage = .complete
        defaults.removeObject(forKey: Self.committedKey)
        configCommitted = false
        leave()
    }

    func leave() {
        guard work == nil || stage == .complete else { return }
        if authTask != nil { cancelAuth() }
        if configCommitted && !isSettings {
            // Not now means no unsolicited resume; Settings can reopen it.
            defaults.set(true, forKey: Self.dismissedKey)
        } else if !isSettings { defaults.set(true, forKey: Self.dismissedKey) }
        isPresented = false
        isSettings = false
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void,
                         onError: @escaping @MainActor (Error) -> Void) {
        work = Task { [weak self] in
            defer { self?.work = nil }
            do { try await operation() } catch { onError(error) }
        }
    }

    private static func authMessage(_ code: String) -> String {
        switch code {
        case "cancelled", "canceled": "Sign-in was cancelled."
        case "timeout", "expired", "deadline_exceeded": "The sign-in expired. Try again for a new link or code."
        case "managed_by_proxy", "managed_auth": "An existing proxy manages this account. Its sign-in wasn’t changed."
        case "callback_unavailable", "callback_in_use", "callback_port_in_use": "The browser couldn’t return to term-llm. Close the other sign-in and try again."
        default: "Couldn’t finish sign-in. Check your connection and try again, or continue with another provider."
        }
    }

    private static func applyMessage(_ code: String?) -> String {
        switch code {
        case "config_exists", "config_changed": "A configuration appeared or changed while you were setting up. It hasn’t been replaced. Choose Check Again."
        case "provider_unavailable", "provider_not_ready": "A selected provider is no longer available. Choose Check Again."
        default: "The provider choices couldn’t be saved safely. Check your configuration and try again."
        }
    }
}
