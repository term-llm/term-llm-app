import Darwin
import Foundation
import XCTest
@testable import TermLLMMacKit

@MainActor
final class ProviderOnboardingTests: XCTestCase {
    func testInspectUsesCoreEnvironmentAndDecodesProviderStates() async throws {
        let home = URL(fileURLWithPath: "/tmp/onboarding fixture home")
        let environment = ProviderOnboardingClient.environment(home: home)
        XCTAssertTrue(environment["PATH"]?.split(separator: ":").contains("/tmp/onboarding fixture home/.local/bin") == true)
        let client = try fixture(#"""
        [ "$*" = 'setup inspect --json' ] || exit 2
        [ "$TERM_LLM_NO_PROMPT:$TERM_LLM_SKIP_UPDATE_CHECK" = '1:1' ] || exit 3
        case ":$PATH:" in
          *':/tmp/onboarding fixture home/.local/bin:'*) ;;
          *) exit 4 ;;
        esac
        printf '%s\n' '{"schema_version":1,"config_state":"existing","default_provider":"custom","providers":[{"id":"claude-bin","state":"installed","enabled":true,"executable":"/tmp/claude"},{"id":"chatgpt","state":"credentials_found","enabled":true},{"id":"grok","state":"needs_sign_in","enabled":false,"reason":"Sign in"},{"id":"agy-bin","state":"missing","enabled":false},{"id":"future-provider","state":"unavailable","enabled":false}]}'
        """#, environment: environment)

        let result = try await client.inspect()
        XCTAssertEqual(result.schemaVersion, 1)
        XCTAssertEqual(result.configState, .existing)
        XCTAssertEqual(result.defaultProvider, "custom")
        XCTAssertEqual(result.providers.map(\.state), [.installed, .credentialsFound, .needsSignIn, .missing, .unavailable])
        XCTAssertEqual(result.providers.first?.executable, "/tmp/claude")
        XCTAssertEqual(result.providers.first?.enabled, true)
        XCTAssertEqual(result.providers[2].reason, "Sign in")
    }

    func testInspectExposesStructuredInvalidConfiguration() async throws {
        let client = try fixture(#"""
        printf '%s\n' '{"schema_version":1,"config_state":"invalid","providers":[],"error":"invalid config"}'
        exit 1
        """#)
        let result = try await client.inspect()
        XCTAssertEqual(result.configState, .invalid)
        XCTAssertEqual(result.error, "invalid config")
    }

    func testApplyWritesVersionedJSONToStdinAndReturnsStructuredFailure() async throws {
        let dir = try directory()
        let input = dir.appendingPathComponent("input.json")
        let client = try fixture(#"""
        [ "$*" = 'setup apply --json' ] || exit 2
        /bin/cat > "$CAPTURE_INPUT"
        printf '%s\n' '{"schema_version":1,"ok":false,"error_code":"config_exists"}'
        exit 1
        """#, environment: ["CAPTURE_INPUT": input.path])
        let result = try await client.apply(.init(mode: .create, providers: ["claude-bin", "chatgpt"], defaultProvider: "chatgpt"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: input)) as? NSDictionary)
        XCTAssertEqual(object, ["schema_version": 1, "mode": "create", "providers": ["claude-bin", "chatgpt"], "default_provider": "chatgpt"])
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.errorCode, "config_exists")
    }

    func testApplyRejectsUnknownSlugsBeforeLaunching() async throws {
        let client = ProviderOnboardingClient(executable: URL(fileURLWithPath: "/invalid-onboarding-executable"))
        await expectError(.invalidProvider) { try await client.apply(.init(mode: .update, providers: ["--json"])) }
        await expectError(.invalidProvider) { try await client.apply(.init(mode: .update, providers: ["grok-bin"])) }
        await expectError(.invalidProvider) { try await client.apply(.init(mode: .update, providers: ["grok", "grok"])) }
        await expectError(.invalidProvider) { try await client.apply(.init(mode: .update, providers: ["grok"], defaultProvider: "custom")) }
        await expectError(.launchFailed) { try await collect(client) }
    }

    func testApplyUpdateCanOmitDefaultProvider() async throws {
        let client = try fixture(#"""
        case "$(/bin/cat)" in
          *default_provider*) exit 2 ;;
        esac
        printf '%s\n' '{"schema_version":1,"ok":true}'
        """#)
        let result = try await client.apply(.init(mode: .update, providers: ["agy-bin", "grok"]))
        XCTAssertTrue(result.ok)
        XCTAssertNil(result.errorCode)
    }

    func testAuthStreamsFragmentedCRLFDeviceEventBeforeProcessExit() async throws {
        let gate = try directory().appendingPathComponent("next")
        let client = try fixture(#"""
        [ "$*" = 'auth login grok --json' ] || exit 2
        printf '%s' '{"schema_version":1,"type":"device_'
        /bin/sleep 0.04
        printf '%s\r\n' 'code","verification_url":"https://auth.x.ai/device","verification_url_complete":"https://auth.x.ai/device?code=ABCD","user_code":"ABCD","expires_in":600}'
        while [ ! -f "$GATE" ]; do /bin/sleep 0.02; done
        printf '%s' '{"schema_version":1,"type":"success"}'
        """#, environment: ["GATE": gate.path])
        var events = client.login(.grok).makeAsyncIterator()
        let first = try await events.next()
        XCTAssertEqual(first, .deviceCode(verificationURL: URL(string: "https://auth.x.ai/device")!,
                                          verificationURLComplete: URL(string: "https://auth.x.ai/device?code=ABCD")!,
                                          userCode: "ABCD", expiresIn: 600))
        try Data().write(to: gate)
        let last = try await events.next()
        XCTAssertEqual(last, .success)
        let end = try await events.next()
        XCTAssertNil(end)
    }

    func testAuthDeliversBrowserAndStructuredFailureEvenOnNonzeroExit() async throws {
        let client = try fixture(#"""
        [ "$*" = 'auth login chatgpt --json' ] || exit 2
        printf '%s\n' '{"schema_version":1,"type":"browser","authorization_url":"https://auth.openai.com/oauth/authorize"}'
        printf '%s\n' '{"schema_version":1,"type":"error","error_code":"authorization_denied"}'
        exit 1
        """#)
        let events = try await collect(client)
        XCTAssertEqual(events, [.browser(authorizationURL: URL(string: "https://auth.openai.com/oauth/authorize")!),
                                .error(errorCode: "authorization_denied")])
    }

    func testAuthRejectsNonHTTPSRelativeAndCredentialBearingURLs() async throws {
        for url in ["file:///etc/passwd", "http://example.com", "//example.com", "https://alice@example.com", "https:///path"] {
            let client = try fixture("""
            printf '%s\\n' '{"schema_version":1,"type":"device_code","verification_url":"https://auth.x.ai/device","verification_url_complete":"\(url)","user_code":"ABCD"}'
            """)
            await expectError(.invalidAuthURL) { try await collect(client) }
        }
    }

    func testVersionsAreValidatedAndAuthRequiresTerminalResult() async throws {
        let wrongSetup = try fixture(#"printf '%s\n' '{"schema_version":2,"config_state":"missing","providers":[]}'"#)
        await expectError(.unsupportedSchemaVersion) { try await wrongSetup.inspect() }
        let wrongAuth = try fixture(#"printf '%s\n' '{"schema_version":2,"type":"success"}'"#)
        await expectError(.unsupportedSchemaVersion) { try await collect(wrongAuth) }
        let auth = try fixture(#"printf '%s\n' '{"schema_version":1,"type":"device_code","verification_url":"https://auth.x.ai/device","user_code":"ABCD"}'"#)
        await expectError(.missingAuthResult) { try await collect(auth) }
        let falseSuccess = try fixture(#"""
        printf '%s\n' '{"schema_version":1,"type":"success"}'
        exit 7
        """#)
        await expectError(.commandFailed(status: 7)) { try await collect(falseSuccess) }
    }

    func testLocalErrorsNeverIncludeRawProcessOutput() async throws {
        let client = try fixture(#"""
        /usr/bin/head -c 1048576 /dev/zero >&2
        printf '%s\n' 'secret-stdout'
        printf '%s\n' 'secret-stderr' >&2
        exit 7
        """#)
        await expectError(.commandFailed(status: 7)) { try await client.inspect() }
        await expectError(.invalidResponse) { try await collect(client) }
    }

    func testOutputCapsAndTimeout() async throws {
        let large = try fixture("exec /usr/bin/head -c 300000 /dev/zero")
        await expectError(.outputLimitExceeded) { try await large.inspect() }
        await expectError(.outputLimitExceeded) { try await collect(large) }
        let silent = try fixture("exec /bin/sleep 10", timeout: 0.15)
        await expectError(.timedOut) { try await collect(silent) }
    }

    func testCancellingConsumerKillsActualChildEvenWhenItIgnoresTerminate() async throws {
        let pidFile = try directory().appendingPathComponent("child.pid")
        let client = try fixture(#"""
        trap '' TERM
        printf '%d\n' "$$" > "$CHILD_PID"
        printf '%s\n' '{"schema_version":1,"type":"browser","authorization_url":"https://auth.openai.com/"}'
        exec /bin/sleep 20
        """#, environment: ["CHILD_PID": pidFile.path], timeout: 5)
        let firstEvent = expectation(description: "received auth event")
        let task = Task {
            for try await _ in client.login(.chatgpt) { firstEvent.fulfill() }
        }
        defer { task.cancel() }
        await fulfillment(of: [firstEvent], timeout: 2)
        let contents = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(Int32(contents))
        XCTAssertEqual(kill(pid, 0), 0, "child must be live when cancellation starts")

        task.cancel()
        _ = try await task.value
        let deadline = ContinuousClock.now + .seconds(2)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    private func collect(_ client: ProviderOnboardingClient) async throws -> [ProviderAuthEvent] {
        var result: [ProviderAuthEvent] = []
        for try await event in client.login(.chatgpt) { result.append(event) }
        return result
    }

    private func expectError<T>(_ expected: ProviderOnboardingError, file: StaticString = #filePath, line: UInt = #line,
                                _ run: () async throws -> T) async {
        do {
            _ = try await run()
            XCTFail("Expected an onboarding error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ProviderOnboardingError, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("secret-"), file: file, line: line)
        }
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func fixture(_ script: String, environment: [String: String] = [:], timeout: TimeInterval = 3) throws -> ProviderOnboardingClient {
        let executable = try directory().appendingPathComponent("fake-term-llm")
        try ("#!/bin/sh\n" + script + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return ProviderOnboardingClient(executable: executable, environment: environment, setupTimeout: timeout, authTimeout: timeout)
    }
}
