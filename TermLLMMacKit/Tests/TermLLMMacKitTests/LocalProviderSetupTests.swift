import XCTest
@testable import TermLLMMacKit

final class LocalProviderSetupTests: XCTestCase {
    private let executable = URL(fileURLWithPath: "/bin/sh")

    func testProviderSendsPrivateFileReferenceButNeverKeyToCLI() throws {
        try withSupportDirectory { directory in
            let key = "fixture-not-a-real-key"
            let runner = FakeCommandRunner()
            try LocalProviderSetup(provider: .anthropic, apiKey: "  \(key)\n").save(
                executable: executable, supportDirectory: directory, runner: runner)

            let commands = runner.calls.map(\.arguments)
            XCTAssertEqual(commands.count, 3)
            XCTAssertTrue(commands.allSatisfy { Array($0.prefix(3)) == ["config", "set", "--"] })
            XCTAssertFalse(commands.flatMap { $0 }.contains { $0.contains(key) })
            let name = try XCTUnwrap(commands.last?.last)
            XCTAssertEqual(Array(commands[0].suffix(2)), ["providers.\(name).type", "anthropic"])
            XCTAssertEqual(commands[1][3], "providers.\(name).api_key")
            XCTAssertEqual(commands[2][3], "default_provider")
            let file = try XCTUnwrap(URL(string: commands[1][4]))
            XCTAssertTrue(file.isFileURL)
            XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "provider-credentials")
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), key)
            XCTAssertEqual(try permissions(file), 0o600)
            XCTAssertEqual(try permissions(file.deletingLastPathComponent()), 0o700)
        }
    }

    func testLoopbackProviderUsesExactModelAndNeedsNoKeyFile() throws {
        try withSupportDirectory { directory in
            let runner = FakeCommandRunner()
            try LocalProviderSetup(provider: .compatible, baseURL: "http://127.0.0.1:11434/v1", model: "fixture/chat").save(
                executable: executable, supportDirectory: directory, runner: runner)
            let commands = runner.calls.map(\.arguments)
            let name = try XCTUnwrap(commands.last?.last)
            XCTAssertEqual(commands.map { Array($0.suffix(2)) }, [
                ["providers.\(name).type", "openai_compatible"],
                ["providers.\(name).base_url", "http://127.0.0.1:11434/v1"],
                ["providers.\(name).model", "fixture/chat"],
                ["default_provider", name],
            ])
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    func testUnsafeAddressesAndMissingCredentialsNeverRunTheCLI() throws {
        try withSupportDirectory { directory in
            let runner = FakeCommandRunner()
            for address in ["http://192.168.1.1/v1", "http://localhost.example.test/v1", "https://user:key@example.test/v1",
                            "https://example.test/v1?token=x", "https://example.test/v1#token", "file:///tmp/model"] {
                let setup = LocalProviderSetup(provider: .compatible, baseURL: address, model: "fixture-chat", apiKey: "not-real")
                XCTAssertFalse(setup.isValid, address)
                XCTAssertThrowsError(try setup.save(executable: executable, supportDirectory: directory, runner: runner))
            }
            XCTAssertFalse(LocalProviderSetup(provider: .compatible, baseURL: "https://example.test/v1", model: "fixture-chat").isValid)
            XCTAssertFalse(LocalProviderSetup(provider: .compatible, baseURL: "http://localhost:8000/v1").isValid)
            XCTAssertFalse(LocalProviderSetup(provider: .openAI, apiKey: "bad\nkey").isValid)
            XCTAssertTrue(runner.calls.isEmpty)
        }
    }

    func testCLIErrorIsRedactedAndDoesNotSetDefault() throws {
        try withSupportDirectory { directory in
            let runner = FakeCommandRunner()
            runner.enqueue(CommandResult(status: 0, stdout: "", stderr: ""))
            runner.enqueue(CommandResult(status: 1, stdout: "", stderr: "private diagnostic from core"))
            XCTAssertThrowsError(try LocalProviderSetup(provider: .openAI, apiKey: "fixture").save(
                executable: executable, supportDirectory: directory, runner: runner)) {
                XCTAssertFalse($0.localizedDescription.contains("private diagnostic"))
            }
            XCTAssertEqual(runner.calls.count, 2)
            XCTAssertFalse(runner.calls.contains { $0.arguments.contains("default_provider") })
        }
    }

    func testExistingConfigurationMakesNoChanges() throws {
        try withSupportDirectory { directory in
            let runner = FakeCommandRunner()
            try LocalProviderSetup(provider: .existing).save(executable: executable, supportDirectory: directory, runner: runner)
            XCTAssertTrue(runner.calls.isEmpty)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    func testCredentialDirectoryMustNotBeASymlinkOrGroupReadable() throws {
        try withSupportDirectory { directory in
            let provider = LocalProviderSetup(provider: .openAI, apiKey: "fixture")
            let runner = FakeCommandRunner()
            let vault = directory.appendingPathComponent("provider-credentials")
            let target = directory.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.createSymbolicLink(at: vault, withDestinationURL: target)
            XCTAssertThrowsError(try provider.save(executable: executable, supportDirectory: directory, runner: runner))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
            try FileManager.default.removeItem(at: vault)
            try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o755])
            XCTAssertThrowsError(try provider.save(executable: executable, supportDirectory: directory, runner: runner))
            XCTAssertTrue(runner.calls.isEmpty)
        }
    }

    private func permissions(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private func withSupportDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
