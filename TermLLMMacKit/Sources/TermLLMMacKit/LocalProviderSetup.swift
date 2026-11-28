import Darwin
import Foundation

/// Initial provider setup uses the core's config writer. The only credential
/// value it receives is a reference to a user-only file, never the API key.
public struct LocalProviderSetup: Sendable {
    public enum Provider: String, CaseIterable, Identifiable, Sendable {
        case openAI = "openai"
        case anthropic
        case compatible = "openai_compatible"
        case existing

        public var id: Self { self }
        public var title: String {
            switch self {
            case .openAI: "OpenAI"
            case .anthropic: "Anthropic"
            case .compatible: "OpenAI-compatible"
            case .existing: "Use existing configuration"
            }
        }
    }

    public var provider: Provider
    public var baseURL: String
    public var model: String
    public var apiKey: String

    public init(provider: Provider = .openAI, baseURL: String = "", model: String = "", apiKey: String = "") {
        self.provider = provider
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
    }

    public var isValid: Bool { (try? validated()) != nil }

    private enum SetupError: LocalizedError {
        case invalid, credential, configuration
        var errorDescription: String? {
            switch self {
            case .invalid: "Enter a valid provider address, model and API key where required."
            case .credential: "Couldn’t save the provider key in a private file."
            case .configuration: "Couldn’t save the provider to the term-llm configuration. Check that its configuration file is writable and try again."
            }
        }
    }

    private func validated() throws -> (key: String, endpoint: URL?, model: String) {
        if provider == .existing { return ("", nil, "") }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = self.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.count <= 8192, !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw SetupError.invalid
        }
        guard provider == .compatible else {
            guard !key.isEmpty else { throw SetupError.invalid }
            return (key, nil, "")
        }
        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.contains("$"), !address.contains("\\"),
              let parts = URLComponents(string: address), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let endpoint = parts.url, !model.isEmpty, !model.contains("$"),
              !model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw SetupError.invalid }
        let loopback = ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host)
        guard parts.scheme?.lowercased() == "https" || (parts.scheme?.lowercased() == "http" && loopback),
              loopback || !key.isEmpty else { throw SetupError.invalid }
        return (key, endpoint, model)
    }

    /// Add a separate provider entry so existing provider credentials/options
    /// (particularly API-key references and custom endpoints) stay untouched.
    /// Select it only after every setting has been accepted by the CLI.
    public func save(executable: URL, supportDirectory: URL, runner: CommandRunning) throws {
        let (key, endpoint, model) = try validated()
        guard provider != .existing else { return }
        let id = UUID().uuidString.lowercased()
        let name = "mac-\(provider == .compatible ? "endpoint" : provider.rawValue)-\(id.prefix(8))"
        let prefix = "providers.\(name)"
        var settings = [("\(prefix).type", provider.rawValue)]
        if let endpoint {
            settings += [("\(prefix).base_url", endpoint.absoluteString), ("\(prefix).model", model)]
        }
        if !key.isEmpty {
            let file = try Self.writeCredential(key, in: supportDirectory, id: id)
            // Keep the private file if a command fails after writing its
            // reference: even a partial provider entry must not dangle.
            settings.append(("\(prefix).api_key", file.absoluteString))
        }
        settings.append(("default_provider", name))
        do {
            for (path, value) in settings {
                let command = try runner.run(executable: executable, arguments: ["config", "set", "--", path, value],
                                             environment: ["TERM_LLM_NO_PROMPT": "1", "TERM_LLM_SKIP_UPDATE_CHECK": "1"], timeout: 15)
                guard command.succeeded else { throw SetupError.configuration }
            }
        } catch {
            // Never surface CLI output here: diagnostics can contain unrelated
            // credentials from an existing configuration or environment.
            throw SetupError.configuration
        }
    }

    private static func writeCredential(_ key: String, in supportDirectory: URL, id: String) throws -> URL {
        let directory = supportDirectory.appendingPathComponent("provider-credentials", isDirectory: true)
        let file = directory.appendingPathComponent(id)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            // An existing directory is fine only if it is real and private.
        }
        var attributes = stat()
        guard lstat(directory.path, &attributes) == 0,
              (attributes.st_mode & S_IFMT) == S_IFDIR,
              attributes.st_uid == getuid(), (attributes.st_mode & 0o777) == 0o700 else { throw SetupError.credential }
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SetupError.credential }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(key.utf8))
            try handle.close()
            return file
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
            throw SetupError.credential
        }
    }
}
