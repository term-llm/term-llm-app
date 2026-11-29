import Darwin
import Foundation
import os

public enum ProviderConfigState: String, Decodable, Sendable {
    case missing, existing, invalid
}

public enum ProviderSetupState: String, Decodable, Sendable {
    case missing, installed, unavailable
    case credentialsFound = "credentials_found"
    case needsSignIn = "needs_sign_in"
}

public struct ProviderSetupStatus: Decodable, Equatable, Sendable {
    public let id: String
    public let state: ProviderSetupState
    public let enabled: Bool
    public let executable: String?
    public let reason: String?
}

public struct ProviderSetupInspection: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let configState: ProviderConfigState
    public let defaultProvider: String?
    public let providers: [ProviderSetupStatus]
    /// Core's config error. Treat as data, not as a diagnostic to log.
    public let error: String?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case configState = "config_state"
        case defaultProvider = "default_provider"
        case providers, error
    }
}

public struct ProviderSetupRequest: Encodable, Equatable, Sendable {
    public enum Mode: String, Encodable, Sendable { case create, update }

    public let schemaVersion = 1
    public let mode: Mode
    public let providers: [String]
    public let defaultProvider: String?

    public init(mode: Mode, providers: [String], defaultProvider: String? = nil) {
        self.mode = mode
        self.providers = providers
        self.defaultProvider = defaultProvider
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case mode, providers
        case defaultProvider = "default_provider"
    }
}

public struct ProviderSetupResult: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let ok: Bool
    public let errorCode: String?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case ok
        case errorCode = "error_code"
    }
}

public enum ProviderAuthProvider: String, Sendable {
    case chatgpt, grok
}

public enum ProviderAuthEvent: Equatable, Sendable {
    /// URLs and codes are for the active sign-in UI only, not logs or persistence.
    case deviceCode(verificationURL: URL, verificationURLComplete: URL?, userCode: String, expiresIn: Int?)
    case browser(authorizationURL: URL)
    case success
    case error(errorCode: String)
}

public enum ProviderOnboardingError: Error, Equatable, LocalizedError, Sendable {
    case invalidProvider
    case launchFailed
    case transportFailed
    case timedOut
    case outputLimitExceeded
    case invalidResponse
    case unsupportedSchemaVersion
    case invalidAuthURL
    case missingAuthResult
    case commandFailed(status: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidProvider: "The setup request contains an unsupported provider."
        case .launchFailed: "Could not launch term-llm."
        case .transportFailed: "Could not communicate with term-llm."
        case .timedOut: "The term-llm command timed out."
        case .outputLimitExceeded: "The term-llm response was too large."
        case .invalidResponse: "term-llm returned an invalid setup or sign-in response."
        case .unsupportedSchemaVersion: "This version of term-llm uses an unsupported setup or sign-in format."
        case .invalidAuthURL: "term-llm returned an unsafe sign-in URL."
        case .missingAuthResult: "term-llm ended without reporting a sign-in result."
        case .commandFailed(let status): "term-llm exited with status \(status)."
        }
    }
}

/// Uses the caller's already-resolved core executable, never a PATH lookup.
public struct ProviderOnboardingClient: Sendable {
    private let executable: URL
    private let commandEnvironment: [String: String]
    private let setupTimeout: TimeInterval
    private let authTimeout: TimeInterval

    public init(executable: URL, environment: [String: String]? = nil) {
        self.init(executable: executable, environment: environment, setupTimeout: 20, authTimeout: 20 * 60)
    }

    // Small deadlines can be injected into subprocess fixture tests.
    init(executable: URL, environment: [String: String]?, setupTimeout: TimeInterval, authTimeout: TimeInterval) {
        self.executable = executable
        self.setupTimeout = setupTimeout
        self.authTimeout = authTimeout
        var merged = ProcessInfo.processInfo.environment
        merged.merge(Self.environment()) { _, new in new }
        merged.merge(environment ?? [:]) { _, new in new }
        self.commandEnvironment = merged
    }

    /// Overrides for the core command environment. Pass the same overrides to
    /// the service controller so it and setup discover the same provider CLIs.
    public static func environment(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: String] {
        let localBin = home.appendingPathComponent(".local/bin", isDirectory: true).path
        let path = [ProcessCommandRunner.defaultPATH, localBin, ProcessInfo.processInfo.environment["PATH"]]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
        return ["PATH": path, "TERM_LLM_NO_PROMPT": "1", "TERM_LLM_SKIP_UPDATE_CHECK": "1"]
    }

    public func inspect() async throws -> ProviderSetupInspection {
        let (status, output) = try await runSetup(["setup", "inspect", "--json"])
        let inspection: ProviderSetupInspection = try Self.decodeSetup(output, status: status)
        guard status == 0 || inspection.configState == .invalid else {
            throw ProviderOnboardingError.commandFailed(status: status)
        }
        return inspection
    }

    public func apply(_ request: ProviderSetupRequest) async throws -> ProviderSetupResult {
        guard request.providers.allSatisfy(Self.setupProviders.contains),
              Set(request.providers).count == request.providers.count,
              request.defaultProvider.map(Self.setupProviders.contains) ?? true else {
            throw ProviderOnboardingError.invalidProvider
        }
        let input = try JSONEncoder().encode(request)
        let (status, output) = try await runSetup(["setup", "apply", "--json"], input: input)
        let result: ProviderSetupResult = try Self.decodeSetup(output, status: status)
        guard status == 0 || !result.ok else {
            throw ProviderOnboardingError.commandFailed(status: status)
        }
        return result
    }

    /// Cancelling the task awaiting this stream cancels the subprocess. Stream
    /// one login at a time and consume it through its terminal event or error.
    public func login(_ provider: ProviderAuthProvider) -> AsyncThrowingStream<ProviderAuthEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation in
            let cancellation = OnboardingCancellation()
            continuation.onTermination = { _ in cancellation.cancel() }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    var events = AuthEventReader { event in
                        switch continuation.yield(event) {
                        case .enqueued: break
                        case .dropped: throw ProviderOnboardingError.outputLimitExceeded
                        case .terminated: throw CancellationError()
                        @unknown default: throw ProviderOnboardingError.transportFailed
                        }
                    }
                    let status = try run(["auth", "login", provider.rawValue, "--json"], timeout: authTimeout,
                                         cancellation: cancellation) { try events.append($0) }
                    try cancellation.check()
                    try events.finish(status: status)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // Matches the schema-v1 Go setup provider list, not the full core registry.
    private static let setupProviders: Set<String> = ["claude-bin", "agy-bin", "chatgpt", "grok"]

    private func runSetup(_ arguments: [String], input: Data? = nil) async throws -> (Int32, Data) {
        let cancellation = OnboardingCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        var output = Data()
                        let status = try run(arguments, input: input, timeout: setupTimeout, cancellation: cancellation) {
                            output.append(contentsOf: $0)
                        }
                        try cancellation.check()
                        continuation.resume(returning: (status, output))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func decodeSetup<T: Decodable>(_ output: Data, status: Int32) throws -> T {
        do {
            return try decodeV1(T.self, from: output)
        } catch ProviderOnboardingError.invalidResponse where status != 0 {
            throw ProviderOnboardingError.commandFailed(status: status)
        }
    }
}

private struct OnboardingSchema: Decodable {
    let schemaVersion: Int
    enum CodingKeys: String, CodingKey { case schemaVersion = "schema_version" }
}

private func decodeV1<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    let decoder = JSONDecoder()
    do {
        guard try decoder.decode(OnboardingSchema.self, from: data).schemaVersion == 1 else {
            throw ProviderOnboardingError.unsupportedSchemaVersion
        }
        return try decoder.decode(type, from: data)
    } catch let error as ProviderOnboardingError {
        throw error
    } catch {
        // Decoding errors may include part of the response. Never forward them.
        throw ProviderOnboardingError.invalidResponse
    }
}

private struct AuthEventReader {
    private struct WireEvent: Decodable {
        enum Kind: String, Decodable { case deviceCode = "device_code", browser, success, error }
        let type: Kind
        let verificationURL: String?
        let verificationURLComplete: String?
        let authorizationURL: String?
        let userCode: String?
        let expiresIn: Int?
        let errorCode: String?

        enum CodingKeys: String, CodingKey {
            case type
            case verificationURL = "verification_url"
            case verificationURLComplete = "verification_url_complete"
            case authorizationURL = "authorization_url"
            case userCode = "user_code"
            case expiresIn = "expires_in"
            case errorCode = "error_code"
        }
    }

    private var line = Data()
    private var terminal: ProviderAuthEvent?
    private let emit: (ProviderAuthEvent) throws -> Void

    init(emit: @escaping (ProviderAuthEvent) throws -> Void) { self.emit = emit }

    mutating func append(_ bytes: ArraySlice<UInt8>) throws {
        var rest = bytes
        while let newline = rest.firstIndex(of: 0x0A) {
            try appendLineBytes(rest[..<newline])
            try parseLine()
            rest = rest.dropFirst(newline - rest.startIndex + 1)
        }
        try appendLineBytes(rest)
    }

    private mutating func appendLineBytes(_ bytes: ArraySlice<UInt8>) throws {
        guard line.count + bytes.count <= 16 * 1024 else { throw ProviderOnboardingError.outputLimitExceeded }
        line.append(contentsOf: bytes)
    }

    private mutating func parseLine() throws {
        defer { line.removeAll(keepingCapacity: true) }
        if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return }
        guard terminal == nil else { throw ProviderOnboardingError.invalidResponse }
        let wire = try decodeV1(WireEvent.self, from: line)
        switch wire.type {
        case .deviceCode:
            guard let userCode = wire.userCode, !userCode.isEmpty,
                  userCode.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) }),
                  wire.expiresIn.map({ $0 > 0 }) ?? true else {
                throw ProviderOnboardingError.invalidResponse
            }
            try emit(.deviceCode(verificationURL: try Self.validURL(wire.verificationURL),
                                 verificationURLComplete: try wire.verificationURLComplete.map(Self.validURL),
                                 userCode: userCode, expiresIn: wire.expiresIn))
        case .browser:
            try emit(.browser(authorizationURL: try Self.validURL(wire.authorizationURL)))
        case .success:
            terminal = .success
        case .error:
            guard let code = wire.errorCode, !code.isEmpty else { throw ProviderOnboardingError.invalidResponse }
            terminal = .error(errorCode: code)
        }
    }

    mutating func finish(status: Int32) throws {
        try parseLine()
        switch terminal {
        case .error(let code): try emit(.error(errorCode: code))
        case .success where status == 0: try emit(.success)
        default:
            guard status == 0 else { throw ProviderOnboardingError.commandFailed(status: status) }
            throw ProviderOnboardingError.missingAuthResult
        }
    }

    private static func validURL(_ value: String?) throws -> URL {
        guard let value,
              value.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) && $0 != "\\" }),
              let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else {
            throw ProviderOnboardingError.invalidAuthURL
        }
        return url
    }
}

private struct OnboardingCancellation: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    func cancel() { cancelled.withLock { $0 = true } }
    func check() throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }
}

private extension ProviderOnboardingClient {
    /// Runs only on a worker queue. A single owner controls Process and pipe
    /// lifetime, with nonblocking I/O and bounded polling for cancellation.
    func run(_ arguments: [String], input: Data? = nil, timeout: TimeInterval,
             cancellation: OnboardingCancellation, receive: (ArraySlice<UInt8>) throws -> Void) throws -> Int32 {
        try cancellation.check()
        let deadline = DispatchTime.now() + timeout
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = commandEnvironment
        let stdout = Pipe()
        let stdin = input.map { _ in Pipe() }
        let reader = stdout.fileHandleForReading
        let writer = stdin?.fileHandleForWriting
        defer {
            try? reader.close()
            try? stdout.fileHandleForWriting.close()
            try? stdin?.fileHandleForReading.close()
            try? writer?.close()
        }
        let readFD = reader.fileDescriptor
        try Self.setNonblocking(readFD)
        if let writer {
            try Self.setNonblocking(writer.fileDescriptor)
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) >= 0 else {
                throw ProviderOnboardingError.transportFailed
            }
        }
        process.standardOutput = stdout
        // No error output is retained; it can contain provider credentials.
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin.map { $0 as Any } ?? FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw ProviderOnboardingError.launchFailed }
        defer {
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + .milliseconds(200)) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + .milliseconds(200))
                }
            }
        }
        try? stdout.fileHandleForWriting.close()
        try? stdin?.fileHandleForReading.close()

        var inputFD = writer?.fileDescriptor ?? -1
        var inputOffset = 0
        var outputFD = readFD
        var outputCount = 0
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try cancellation.check()
            let running = process.isRunning
            if running && DispatchTime.now() >= deadline { throw ProviderOnboardingError.timedOut }

            if running, inputFD >= 0, let input {
                let written = input.withUnsafeBytes { bytes in
                    write(inputFD, bytes.baseAddress?.advanced(by: inputOffset), bytes.count - inputOffset)
                }
                if written > 0 { inputOffset += written }
                let writeError = written < 0 ? errno : 0
                if inputOffset == input.count || writeError == EPIPE {
                    try? writer?.close() // EOF marks the end of the JSON input.
                    inputFD = -1
                } else if written < 0 && writeError != EAGAIN && writeError != EWOULDBLOCK && writeError != EINTR {
                    throw ProviderOnboardingError.transportFailed
                }
            }

            if outputFD >= 0 {
                let count = read(outputFD, &buffer, buffer.count)
                if count > 0 {
                    outputCount += count
                    guard outputCount <= 256 * 1024 else { throw ProviderOnboardingError.outputLimitExceeded }
                    try receive(buffer.prefix(count))
                    continue
                }
                if count == 0 { outputFD = -1 }
                else if errno == EINTR { continue }
                else if errno != EAGAIN && errno != EWOULDBLOCK { throw ProviderOnboardingError.transportFailed }
            }
            // Once the actual child exits, drain pending data without waiting
            // for descendants that may still hold the pipe open.
            if !running { return process.terminationStatus }
            var descriptors = [pollfd(fd: outputFD, events: Int16(POLLIN), revents: 0),
                               pollfd(fd: inputFD, events: Int16(POLLOUT), revents: 0)]
            if poll(&descriptors, nfds_t(descriptors.count), 25) < 0, errno != EINTR {
                throw ProviderOnboardingError.transportFailed
            }
        }
    }

    static func setNonblocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw ProviderOnboardingError.transportFailed
        }
    }
}
