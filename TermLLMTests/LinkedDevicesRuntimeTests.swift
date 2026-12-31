import Foundation
import Network
import WebKit
import XCTest
@testable import TermLLM

@MainActor
final class LinkedDevicesRuntimeTests: XCTestCase {
    @MainActor
    func testCatalogKeysPeerByHostIdentityAndKeepsStableOrigin() throws {
        let suite = "LinkedDevicesRuntimeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HubConnectionStore(defaults: defaults)
        let host = Data(repeating: 7, count: 32)
        let first = try store.saveLinkedDevices(name: "Desk", hostKey: host, bridgePort: 43210, basePath: "/agent")
        XCTAssertTrue(first.isLinkedDevices)
        XCTAssertEqual(first.url.absoluteString, "http://localhost:43210/agent/")

        let renamed = try store.saveLinkedDevices(name: "Renamed", hostKey: host, bridgePort: 54321, basePath: "/other")
        XCTAssertEqual(renamed.id, first.id)
        XCTAssertEqual(renamed.url.absoluteString, "http://localhost:43210/other/",
                       "re-pairing keeps the stable port but adopts the newly signed mount")
        XCTAssertEqual(store.connections.count, 1)

        let document = try HubConnectionStore.validatedDocument(defaults.object(forKey: HubConnectionStore.storageKey))
        XCTAssertEqual(document.connections.first?.linkedDevicesHostKey, LinkedDevicesBase64URL.encode(host))
    }

    @MainActor
    func testCatalogRoundTripsPeerUnderForcedPhysicalHTTPPolicyWithoutDroppingHTTPSSources() throws {
        let https = HubConnection(id: UUID(), name: "Existing", kind: .hub,
                                  url: try XCTUnwrap(URL(string: "https://hub.example/")))
        let peer = HubConnection(id: UUID(), name: "Phone peer", kind: .directNode,
                                 url: try XCTUnwrap(URL(string: "http://localhost:43216/chat/")),
                                 needsKindReview: nil,
                                 linkedDevicesHostKey: LinkedDevicesBase64URL.encode(Data(repeating: 9, count: 32)))
        let raw = try JSONEncoder().encode(HubConnectionStore.Document(connections: [https, peer], selectedID: https.id))
        let decoded = try HubConnectionStore.validatedDocument(raw) { input in
            // Force physical-device semantics: no ordinary HTTP URL is valid.
            guard !input.lowercased().hasPrefix("http:") else { return nil }
            return HubConnectionStore.canonicalURL(input)
        }
        XCTAssertEqual(decoded.connections, [https, peer])
        XCTAssertEqual(decoded.selectedID, https.id)

        var malicious = peer
        malicious.url = try XCTUnwrap(URL(string: "http://127.0.0.1:43216/chat/"))
        let bad = try JSONEncoder().encode(HubConnectionStore.Document(connections: [https, malicious], selectedID: https.id))
        XCTAssertThrowsError(try HubConnectionStore.validatedDocument(bad) { _ in nil })
    }

    func testPeerMountReplacementKeepsUUIDOwnedCapabilityStore() throws {
        let id = UUID()
        let hostKey = LinkedDevicesBase64URL.encode(Data(repeating: 0x19, count: 32))
        let old = HubConnection(id: id, name: "Desk", kind: .directNode,
                                url: try XCTUnwrap(URL(string: "http://localhost:43210/chat/")),
                                needsKindReview: nil, linkedDevicesHostKey: hostKey)
        var movedMount = old
        movedMount.url = try XCTUnwrap(URL(string: "http://localhost:43210/deep/mount/"))
        XCTAssertFalse(HubAggregateStore.shouldRemoveCredentialsWhenReplacing(old, with: movedMount))

        var changedOrigin = movedMount
        changedOrigin.url = try XCTUnwrap(URL(string: "http://localhost:43211/deep/mount/"))
        XCTAssertTrue(HubAggregateStore.shouldRemoveCredentialsWhenReplacing(old, with: changedOrigin))
        XCTAssertTrue(HubAggregateStore.shouldRemoveCredentialsWhenReplacing(old, with: nil))
    }

    func testUUIDBarrierWaitsForOldPurgeBeforeReplacementCookieWrite() async throws {
        let id = UUID()
        let oldConnection = HubConnection(id: id, name: "Desk", kind: .directNode,
                                          url: try XCTUnwrap(URL(string: "http://localhost:43210/chat/")))
        var replacementConnection = oldConnection
        replacementConnection.url = try XCTUnwrap(URL(string: "http://localhost:43210/changed/"))
        let barrier = HubWebsiteDataBarrier()
        var events: [String] = []
        var releasePurge: CheckedContinuation<Void, Never>?
        let old = HubConnectionSecurity(connection: oldConnection, bearerStorage: HubMemoryBearerStorage(),
                                        dataStore: .nonPersistent(), websiteDataBarrier: barrier,
                                        dataPurger: {
            events.append("purge-start")
            await withCheckedContinuation { releasePurge = $0 }
            events.append("purge-end")
        })
        let purge = Task { @MainActor in await old.clearData(epoch: old.epoch) }
        for _ in 0..<100 where releasePurge == nil { await Task.yield() }
        XCTAssertEqual(events, ["purge-start"])
        old.dispose(removeCredentials: false)

        let replacement = HubConnectionSecurity(connection: replacementConnection,
                                                  bearerStorage: HubMemoryBearerStorage(),
                                                  dataStore: .nonPersistent(), websiteDataBarrier: barrier,
                                                  cookieWriter: { _ in events.append("replacement-write") })
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "term_llm_peer", .value: "capability", .domain: "localhost", .path: "/",
        ]))
        let write = Task { @MainActor in
            await replacement.saveCookies([cookie], epoch: replacement.epoch)
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(events, ["purge-start"], "replacement write must remain behind admitted old purge")

        releasePurge?.resume()
        _ = await purge.value
        let wrote = await write.value
        XCTAssertTrue(wrote)
        XCTAssertEqual(events, ["purge-start", "purge-end", "replacement-write"])
        replacement.dispose(removeCredentials: false)
    }

    @MainActor
    func testCatalogRejectsDuplicateLoopbackOriginAndCorruptHostKey() throws {
        let suite = "LinkedDevicesRuntimeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HubConnectionStore(defaults: defaults)
        _ = try store.saveLinkedDevices(name: "One", hostKey: Data(repeating: 1, count: 32), bridgePort: 43211)
        XCTAssertThrowsError(try store.saveLinkedDevices(name: "Two", hostKey: Data(repeating: 2, count: 32), bridgePort: 43211))
    }

    func testPeerSourceCannotOwnNativePushRoute() throws {
        let peer = HubConnection(id: UUID(), name: "Peer", kind: .directNode,
                                 url: try XCTUnwrap(URL(string: "http://localhost:43214/")),
                                 linkedDevicesHostKey: LinkedDevicesBase64URL.encode(Data(repeating: 8, count: 32)))
        XCTAssertNil(PushCenter.owningConnection(for: peer.url.appendingPathComponent("chat/1"),
                                                  in: [peer], selectedID: peer.id))
        XCTAssertNil(PushCenter.resolveDestination(peer.url.appendingPathComponent("chat/1"), scope: "/",
                                                    in: [peer], selectedID: peer.id))
    }

    func testApprovedOfflineEnrollmentPublishesOnlyAfterOriginReservation() async throws {
        let suite = "LinkedDevicesEnroll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: 0x21, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: 0x22, count: 32))
        credential.deviceID = LinkedDevicesBase64URL.encode(Data(repeating: 0x23, count: 16))
        credential.reconnectCapability = Data(repeating: 0x24, count: 32)
        credential.brokerURL = try XCTUnwrap(URL(string: "https://broker.example"))
        credential.scope = "web-v1"
        credential.basePath = "/chat"
        credential.hostLabel = "Desk"
        try identities.save(credential)
        let catalog = HubConnectionStore(defaults: defaults)
        let listener = ControlledLoopbackListener()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: nil,
                                           makeListener: { listener })
        let task = Task { @MainActor in
            try await runtime.enroll(.init(credential: credential, live: nil), fallbackName: "Linked host",
                                     in: catalog, token: UUID())
        }
        for _ in 0..<100 where !listener.started { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(listener.started)
        XCTAssertTrue(catalog.connections.isEmpty, "catalog must not publish before origin ownership")
        listener.resume(port: 43218)
        let source = try await task.value
        XCTAssertEqual(catalog.connections, [source])
        XCTAssertEqual(source.url.absoluteString, "http://localhost:43218/chat/")
        XCTAssertEqual(runtime.status(for: source.id), .offline)
    }

    func testConnectionLossDuringEnrollmentFinalizesApprovedGrantOffline() async throws {
        let suite = "LinkedDevicesEnrollLoss.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: 0x71, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: 0x72, count: 32))
        credential.deviceID = LinkedDevicesBase64URL.encode(Data(repeating: 0x73, count: 16))
        credential.reconnectCapability = Data(repeating: 0x74, count: 32)
        credential.brokerURL = try XCTUnwrap(URL(string: "https://broker.example"))
        credential.scope = "web-v1"
        credential.basePath = "/chat"
        try identities.save(credential)
        let catalog = HubConnectionStore(defaults: defaults)
        let listener = ControlledLoopbackListener()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: nil, makeListener: { listener })
        let authorization = PeerAuthorizationState(PeerAuthorization(
            peerID: LinkedDevicesBase64URL.encode(host), sessionID: "first", expiresAt: .distantFuture,
            scopePrefix: "/chat"))
        let multiplexer = PeerHTTPMultiplexer(channel: RuntimeTestChannel())
        let live = LinkedDevicesLiveConnection(forwarder: multiplexer, authorization: authorization,
                                               stats: { PeerSessionStats() }, close: {
            multiplexer.close(); authorization.revoke()
        })
        let token = UUID()
        let task = Task { @MainActor in
            try await runtime.enroll(.init(credential: credential, live: live), fallbackName: "Desk",
                                     in: catalog, token: token)
        }
        for _ in 0..<100 where listener.startCount < 1 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(listener.startCount, 1)

        authorization.revoke()
        runtime.pairingTransportClosed(hostKey: host, token: token)
        listener.resume(port: 43221)
        for _ in 0..<100 where listener.startCount < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(listener.startCount, 2, "dead first transport must be replaced by an offline bridge")
        listener.resume(port: 43222)

        let source = try await task.value
        XCTAssertEqual(catalog.connections, [source])
        XCTAssertEqual(source.url.absoluteString, "http://localhost:43222/chat/")
        XCTAssertEqual(runtime.status(for: source.id), .offline)
        XCTAssertNoThrow(try identities.load(hostKey: host))
    }

    func testEnrollmentRollbackPreservesLocalFailureAndExplainsRecovery() async throws {
        let suite = "LinkedDevicesEnrollFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: 0x61, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: 0x62, count: 32))
        credential.basePath = "/"
        try identities.save(credential)
        let catalog = HubConnectionStore(defaults: defaults)
        let runtime = LinkedDevicesRuntime(identities: identities, connector: nil,
                                           makeListener: { FailingEnrollmentListener() })
        do {
            _ = try await runtime.enroll(.init(credential: credential, live: nil), fallbackName: "Desk",
                                         in: catalog, token: UUID())
            XCTFail("Listener failure must reject enrollment")
        } catch let failure as LinkedDevicesPairingFailure {
            XCTAssertTrue(failure.enrollmentRolledBack)
            XCTAssertEqual(failure.stage, .startingLocalBridge)
            let message = failure.localizedDescription
            XCTAssertTrue(message.contains("POSIX 48"))
            XCTAssertTrue(message.contains("port is already in use"))
            XCTAssertTrue(message.contains("No connection was added"))
            XCTAssertTrue(message.contains("Revoke this incomplete device link"))
            XCTAssertFalse(message.contains("credentials have been kept"))
        }
        XCTAssertTrue(catalog.connections.isEmpty)
        XCTAssertThrowsError(try identities.load(hostKey: host))
    }

    func testOfflineEnrollmentWithRealLoopbackListener() async throws {
        let suite = "LinkedDevicesRealEnrollment.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: 0x63, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: 0x64, count: 32))
        credential.basePath = "/"
        try identities.save(credential)
        let catalog = HubConnectionStore(defaults: defaults)
        let runtime = LinkedDevicesRuntime(identities: identities, connector: nil)
        let source = try await runtime.enroll(.init(credential: credential, live: nil), fallbackName: "Desk",
                                             in: catalog, token: UUID())
        XCTAssertEqual(catalog.connections, [source])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(source.url.port), 1024)
        runtime.synchronize([])
    }

    func testHostControlledInvalidBasePathFailsWithoutConstructingURL() async throws {
        let suite = "LinkedDevicesInvalidPath.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: 0x79, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: 0x7A, count: 32))
        credential.basePath = "/host controlled space"
        let runtime = LinkedDevicesRuntime(identities: identities, connector: nil,
                                           makeListener: { ControlledLoopbackListener() })
        let catalog = HubConnectionStore(defaults: defaults)
        do {
            _ = try await runtime.enroll(
                .init(credential: credential, live: nil), fallbackName: "Desk", in: catalog, token: UUID())
            XCTFail("Invalid host base path must reject enrollment")
        } catch {}
        XCTAssertTrue(catalog.connections.isEmpty)
    }

    func testRemovingExistingSourceDuringRepairInvalidatesEnrollment() async throws {
        let suite = "LinkedDevicesEnrollRemoval.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: 0x75, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: 0x76, count: 32))
        credential.deviceID = LinkedDevicesBase64URL.encode(Data(repeating: 0x77, count: 16))
        credential.reconnectCapability = Data(repeating: 0x78, count: 32)
        credential.brokerURL = try XCTUnwrap(URL(string: "https://broker.example"))
        credential.scope = "web-v1"
        credential.basePath = "/changed"
        try identities.save(credential)
        let catalog = HubConnectionStore(defaults: defaults)
        let existing = try catalog.saveLinkedDevices(name: "Desk", hostKey: host,
                                                      bridgePort: 43223, basePath: "/chat")
        let listener = ControlledLoopbackListener()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: nil, makeListener: { listener })
        runtime.synchronize([existing])
        let task = Task { @MainActor in
            try await runtime.enroll(.init(credential: credential, live: nil), fallbackName: "Desk",
                                     in: catalog, token: UUID())
        }
        for _ in 0..<100 where listener.startCount < 1 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(listener.startCount, 1)

        catalog.remove(existing.id)
        runtime.synchronize(catalog.connections)
        listener.resume(port: 43223)
        do {
            _ = try await task.value
            XCTFail("Removing the source must invalidate in-flight enrollment")
        } catch {}

        XCTAssertTrue(catalog.connections.isEmpty, "removed source must not be recreated by late enrollment")
        XCTAssertNil(runtime.statuses[existing.id])
        do { _ = try await identities.loadAsync(hostKey: host); XCTFail("Removed credential survived") }
        catch { XCTAssertEqual(error as? LinkedDevicesStorageError, .missing) }
    }

    func testLateAttachmentCannotResurrectSourceAfterIdentityChange() async throws {
        let suite = "LinkedDevicesRace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = LinkedDevicesMemoryStorage()
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let host = Data(repeating: 0x31, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: 0x41, count: 32))
        credential.deviceID = LinkedDevicesBase64URL.encode(Data(repeating: 0x51, count: 16))
        credential.reconnectCapability = Data(repeating: 0x61, count: 32)
        credential.brokerURL = try XCTUnwrap(URL(string: "https://broker.example"))
        credential.scope = "web-v1"
        credential.basePath = "/chat"
        try identities.save(credential)
        let catalog = HubConnectionStore(defaults: defaults)
        let source = try catalog.saveLinkedDevices(name: "Desk", hostKey: host, bridgePort: 43219, basePath: "/chat")
        let listener = ControlledLoopbackListener()
        let connector = RuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector,
                                           makeListener: { listener })
        runtime.synchronize([source])
        for _ in 0..<100 where !listener.started { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(listener.started)

        runtime.markIdentityChanged(source.id)
        listener.resume(port: 43219) // deliberately complete the stale await late
        for _ in 0..<100 where !connector.closed.value { try await Task.sleep(nanoseconds: 2_000_000) }

        XCTAssertEqual(runtime.status(for: source.id), .identityChanged)
        XCTAssertTrue(connector.closed.value)
        let transport = try XCTUnwrap(runtime.transport(for: source))
        do {
            _ = try await transport.execute(
                URLRequest(url: source.url.appendingPathComponent("v1/sessions")), onUnauthorized: nil)
            XCTFail("A source with a changed identity must reject transport requests")
        } catch {}
    }

    func testReconnectBackoffIsBounded() {
        XCTAssertEqual(LinkedDevicesRuntime.backoffNanoseconds(attempt: 0), 1_000_000_000)
        XCTAssertEqual(LinkedDevicesRuntime.backoffNanoseconds(attempt: 5), 30_000_000_000)
        XCTAssertEqual(LinkedDevicesRuntime.backoffNanoseconds(attempt: 100), 30_000_000_000)
        XCTAssertTrue(LinkedDevicesRuntime.shouldStopAutomatically(LinkedDevicesBrokerError.superseded))
        XCTAssertTrue(LinkedDevicesRuntime.shouldStopAutomatically(LinkedDevicesBrokerError.quotaExceeded))
        XCTAssertFalse(LinkedDevicesRuntime.shouldStopAutomatically(LinkedDevicesBrokerError.notFound))
        XCTAssertFalse(LinkedDevicesRuntime.shouldStopAutomatically(LinkedDevicesBrokerError.peerOffline))
    }

    func testForegroundWakeCancelsExistingBackoffAndReconnectsImmediately() async throws {
        let connector = FailingRuntimeTestConnector()
        let (runtime, source) = try reconnectWakeFixture(connector: connector, seed: 0x52)
        runtime.synchronize([source])
        await connector.waitForAttempts(1)

        runtime.setForeground(false)
        runtime.setForeground(true)
        await connector.waitForAttempts(2)

        XCTAssertEqual(connector.attemptCount, 2)
        runtime.setForeground(false)
    }

    func testReachabilityWakeCancelsExistingBackoffAndReconnectsImmediately() async throws {
        let connector = FailingRuntimeTestConnector()
        let (runtime, source) = try reconnectWakeFixture(connector: connector, seed: 0x62)
        runtime.synchronize([source])
        await connector.waitForAttempts(1)

        runtime.networkChanged(false)
        runtime.networkChanged(true)
        await connector.waitForAttempts(2)

        XCTAssertEqual(connector.attemptCount, 2)
        runtime.setForeground(false)
    }

    private func reconnectWakeFixture(connector: FailingRuntimeTestConnector, seed: UInt8) throws
        -> (LinkedDevicesRuntime, HubConnection) {
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: seed, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: seed &+ 1, count: 32))
        credential.deviceID = LinkedDevicesBase64URL.encode(Data(repeating: seed &+ 2, count: 16))
        credential.reconnectCapability = Data(repeating: seed &+ 3, count: 32)
        credential.brokerURL = try XCTUnwrap(URL(string: "https://broker.example"))
        credential.scope = "web-v1"
        credential.basePath = "/chat"
        try identities.save(credential)
        let source = HubConnection(id: UUID(), name: "Desk", kind: .directNode,
                                   url: try XCTUnwrap(URL(string: "http://localhost:43225/chat/")),
                                   needsKindReview: nil,
                                   linkedDevicesHostKey: LinkedDevicesBase64URL.encode(host))
        return (LinkedDevicesRuntime(identities: identities, connector: connector,
                                     makeListener: { ControlledLoopbackListener() }), source)
    }
}


private final class ImmediateLoopbackListener: PeerLoopbackListening, @unchecked Sendable {
    func start(port: UInt16?, onConnection: @escaping @Sendable (PeerByteStream) -> Void) async throws -> UInt16 {
        port ?? 43_300
    }
    func stop() {}
}

/// Hands out live connections; counts how many were made and closed.
private final class CountingRuntimeTestConnector: LinkedDevicesSessionConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var connects = 0
    private var closes = 0
    private var connectedHostKeys: [Data] = []
    private var latestChannel: ControlledRuntimeTestChannel?
    private var nextError: LinkedDevicesProtocolError?
    var channel: ControlledRuntimeTestChannel? { lock.withLock { latestChannel } }

    func rejectNextHandshake(with error: LinkedDevicesProtocolError) {
        lock.withLock { nextError = error }
    }
    var hostKeys: [Data] { lock.withLock { connectedHostKeys } }
    var connectCount: Int { lock.withLock { connects } }
    var closeCount: Int { lock.withLock { closes } }

    func reconnect(credential: LinkedDevicesCredential,
                   closed callback: @escaping @Sendable () -> Void) async throws -> LinkedDevicesLiveConnection {
        let error = lock.withLock {
            connects += 1
            connectedHostKeys.append(credential.hostKey)
            defer { nextError = nil }
            return nextError
        }
        if let error { throw error }
        let authorization = PeerAuthorizationState(PeerAuthorization(
            peerID: LinkedDevicesBase64URL.encode(credential.hostKey), sessionID: UUID().uuidString,
            expiresAt: .distantFuture, scopePrefix: credential.basePath ?? "/"))
        let channel = ControlledRuntimeTestChannel()
        lock.withLock { latestChannel = channel }
        let multiplexer = PeerHTTPMultiplexer(channel: channel, authorization: authorization)
        return LinkedDevicesLiveConnection(forwarder: multiplexer, authorization: authorization,
                                           stats: { PeerSessionStats() }, close: { [self] in
            lock.withLock { closes += 1 }
            multiplexer.close(); authorization.revoke(); callback()
        })
    }
}

@MainActor
private final class RuntimeTestClock {
    var now = ContinuousClock.now
}

/// Background lifecycle: podcast playback keeps the app running in the
/// background, where an open connection keeps the radio awake.
extension LinkedDevicesRuntimeTests {
    private func connectedRuntime(seed: UInt8, grace: Duration,
                                  clock: RuntimeTestClock? = nil,
                                  sleepBeforeRetry: @escaping @MainActor (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
                                  capabilityResolver: (@Sendable (any HubTransport, URL) async -> LinkedDevicesHostCapabilities?)? = nil) async throws
        -> (LinkedDevicesRuntime, CountingRuntimeTestConnector, HubConnection) {
        let identities = LinkedDevicesIdentityStore(storage: LinkedDevicesMemoryStorage())
        let host = Data(repeating: seed, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: seed &+ 1, count: 32))
        credential.deviceID = LinkedDevicesBase64URL.encode(Data(repeating: seed &+ 2, count: 16))
        credential.reconnectCapability = Data(repeating: seed &+ 3, count: 32)
        credential.brokerURL = try XCTUnwrap(URL(string: "https://broker.example"))
        credential.scope = "web-v1"
        credential.basePath = "/chat"
        try identities.save(credential)
        let source = HubConnection(id: UUID(), name: "Desk", kind: .directNode,
                                   url: try XCTUnwrap(URL(string: "http://localhost:\(43_300 + Int(seed))/chat/")),
                                   needsKindReview: nil, linkedDevicesHostKey: LinkedDevicesBase64URL.encode(host))
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector,
                                           makeListener: { ImmediateLoopbackListener() }, backgroundGrace: grace,
                                           now: { clock?.now ?? ContinuousClock.now },
                                           sleepBeforeRetry: sleepBeforeRetry,
                                           capabilityResolver: capabilityResolver ?? { _, _ in nil })
        runtime.synchronize([source])
        try await waitUntil { runtime.status(for: source.id).isConnected }
        return (runtime, connector, source)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testBackgroundClosesAnIdleConnectionAfterTheGraceAndReturningReconnects() async throws {
        let (runtime, connector, source) = try await connectedRuntime(seed: 0x81, grace: .milliseconds(50))
        defer { runtime.synchronize([]) }
        runtime.setForeground(false)
        XCTAssertTrue(runtime.status(for: source.id).isConnected, "a quick lock or app switch keeps the connection")
        XCTAssertEqual(connector.closeCount, 0)

        try await waitUntil { connector.closeCount == 1 }
        XCTAssertEqual(runtime.status(for: source.id), .suspended)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(connector.connectCount, 1, "nothing reconnects while the app is in the background")

        runtime.setForeground(true)
        try await waitUntil { runtime.status(for: source.id).isConnected }
        XCTAssertEqual(connector.connectCount, 2)
    }

    func testCapturingPageKeepsTheConnectionUntilItStops() async throws {
        let (runtime, connector, source) = try await connectedRuntime(seed: 0x82, grace: .milliseconds(50))
        defer { runtime.synchronize([]) }
        runtime.setMediaCaptureActive(true, for: source.id)
        runtime.setForeground(false)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(connector.closeCount, 0, "a Live call must keep working while the phone is locked")
        XCTAssertTrue(runtime.status(for: source.id).isConnected)

        runtime.setMediaCaptureActive(false, for: source.id)
        XCTAssertEqual(connector.closeCount, 0, "the grace starts when the call ends")
        try await waitUntil { connector.closeCount == 1 }
        XCTAssertEqual(runtime.status(for: source.id), .suspended)
    }

    func testReturningWithinTheGraceKeepsTheConnection() async throws {
        let clock = RuntimeTestClock()
        let (runtime, connector, source) = try await connectedRuntime(seed: 0x83, grace: .seconds(60), clock: clock)
        defer { runtime.synchronize([]) }
        runtime.setForeground(false)
        clock.now = clock.now + .seconds(59)
        runtime.setForeground(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(connector.closeCount, 0)
        XCTAssertEqual(connector.connectCount, 1)
        XCTAssertTrue(runtime.status(for: source.id).isConnected)
    }

    func testReturningAfterTheGraceReplacesAConnectionTheAppWasSuspendedWith() async throws {
        let clock = RuntimeTestClock()
        let (runtime, connector, source) = try await connectedRuntime(seed: 0x84, grace: .seconds(60), clock: clock)
        defer { runtime.synchronize([]) }
        runtime.setForeground(false)
        // Suspended: the close is still waiting, but its time has passed.
        clock.now = clock.now + .seconds(61)
        runtime.setForeground(true)
        XCTAssertEqual(connector.closeCount, 1, "the host has most likely dropped it already")
        try await waitUntil { runtime.status(for: source.id).isConnected }
        XCTAssertEqual(connector.connectCount, 2)
    }

    func testHTTP401BecomesTerminalOnlyAfterReconnectRejectsGrant() async throws {
        let yes = LinkedDevicesHostCapabilities(deviceTools: true)
        let (runtime, connector, source) = try await connectedRuntime(
            seed: 0x85, grace: .milliseconds(50), capabilityResolver: { _, _ in yes })
        defer { runtime.synchronize([]) }
        try await waitUntil { runtime.advertisesDeviceTools(for: source) }
        runtime.setForeground(false)
        runtime.setMediaCaptureActive(true, for: source.id)

        try await deliverUnauthorizedMutation(to: runtime, connector: connector, source: source)
        try await waitUntil { runtime.status(for: source.id) == .suspended }
        XCTAssertEqual(connector.connectCount, 1, "HTTP 401 alone must not declare revocation")
        XCTAssertEqual(connector.closeCount, 1)
        XCTAssertNil(runtime.capabilities[source.id])
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source))

        connector.rejectNextHandshake(with: .revoked)
        runtime.setForeground(true)
        try await waitUntil { runtime.status(for: source.id) == .revoked }
        XCTAssertEqual(connector.connectCount, 2)
        runtime.reconnectNow(source.id)
        runtime.setForeground(false)
        runtime.setForeground(true)
        XCTAssertEqual(runtime.status(for: source.id), .revoked)
        XCTAssertEqual(connector.connectCount, 2)
    }

    private func deliverUnauthorizedMutation(to runtime: LinkedDevicesRuntime,
                                             connector: CountingRuntimeTestConnector,
                                             source: HubConnection) async throws {
        let channel = try XCTUnwrap(connector.channel)
        let transport = try XCTUnwrap(runtime.transport(for: source))
        var request = URLRequest(url: source.url.appendingPathComponent("v1/responses"))
        request.httpMethod = "POST"
        let callback = RuntimeLockedFlag()
        let pending = Task { [request] in try await transport.execute(request, onUnauthorized: { callback.set() }) }
        defer { pending.cancel() }
        try await waitUntil { channel.sentFrames.first != nil }
        let id = try XCTUnwrap(channel.sentFrames.first?.id)
        try channel.deliver(PeerFrame(type: .responseStart, id: id, status: 401))
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source), "local authorization fails at headers")
        XCTAssertFalse(channel.isOpen, "do not wait for a response body")
        do {
            _ = try await pending.value
            XCTFail("A rejected mutation must not return a successful response")
        } catch {
            guard case .unauthorized? = error as? PeerWireError else {
                XCTFail("Expected a peer session authorization error, got \(error)")
                return
            }
        }
        XCTAssertFalse(callback.value, "a peer HTTP 401 must not purge workspace authorization")
    }
}

private final class GatedRuntimeCredentialStorage: LinkedDevicesSecureStorage, Sendable {
    let memory = LinkedDevicesMemoryStorage()
    let gate = CredentialReadGate()
    private let failingAccount: String?
    init(failingHostKey: Data? = nil) {
        failingAccount = failingHostKey.map { LinkedDevicesIdentityStore.account(hostKey: $0) }
    }
    func read(account: String) throws -> Data? {
        let snapshot = try memory.read(account: account)
        gate.read()
        if account == failingAccount { throw LinkedDevicesStorageError.unavailable(-1) }
        return snapshot
    }
    func write(_ data: Data, account: String) throws { try memory.write(data, account: account) }
    func delete(account: String) throws { try memory.delete(account: account) }
}

extension LinkedDevicesRuntimeTests {
    private func credentialSource(_ identities: LinkedDevicesIdentityStore, seed: UInt8) throws -> HubConnection {
        let host = Data(repeating: seed, count: 32)
        var credential = LinkedDevicesCredential(hostKey: host, deviceSeed: Data(repeating: seed &+ 1, count: 32))
        credential.basePath = "/chat"
        try identities.save(credential)
        return HubConnection(id: UUID(), name: "Peer", kind: .directNode,
                             url: try XCTUnwrap(URL(string: "http://localhost:\(44_000 + Int(seed))/chat/")),
                             linkedDevicesHostKey: LinkedDevicesBase64URL.encode(host))
    }

    func testForegroundReservesSeveralStartsAndReadsCredentialsOffMainThread() async throws {
        let storage = GatedRuntimeCredentialStorage()
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let sources = try [UInt8(0x91), 0x92, 0x93].map { try credentialSource(identities, seed: $0) }
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector,
                                           makeListener: { ImmediateLoopbackListener() })
        defer { storage.gate.resume(); runtime.synchronize([]) }
        runtime.setForeground(false)
        runtime.synchronize(sources)
        XCTAssertEqual(storage.gate.readCount, 0)
        storage.gate.pause()
        runtime.setForeground(true)
        XCTAssertTrue(sources.allSatisfy { runtime.status(for: $0.id) == .connecting })
        try await waitUntil { storage.gate.readCount == 1 }
        // MainActor is responsive while storage is blocked, and reentrant
        // lifecycle/catalog callbacks cannot submit duplicate attempts.
        runtime.synchronize(sources)
        runtime.setForeground(true)
        XCTAssertEqual(connector.connectCount, 0)
        storage.gate.resume()
        try await waitUntil { sources.allSatisfy { runtime.status(for: $0.id).isConnected } }
        XCTAssertEqual(storage.gate.mainThreadReadCount, 0)
        XCTAssertEqual(storage.gate.readCount, sources.count)
        XCTAssertEqual(connector.connectCount, sources.count)
        XCTAssertEqual(Set(connector.hostKeys), Set([UInt8(0x91), 0x92, 0x93].map { Data(repeating: $0, count: 32) }))
    }

    func testRemovalDuringCredentialLoadCannotConnectAndDoesNotWaitForStorageLock() async throws {
        let storage = GatedRuntimeCredentialStorage()
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let source = try credentialSource(identities, seed: 0x94)
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector)
        defer { storage.gate.resume() }
        storage.gate.pause()
        runtime.synchronize([source])
        try await waitUntil { storage.gate.readCount == 1 }
        runtime.synchronize([])
        XCTAssertNil(runtime.statuses[source.id])
        storage.gate.resume()
        // This queued load drains the earlier removal, proving deletion as well
        // as immediate invalidation without ever waiting on the lock on main.
        let host = try XCTUnwrap(LinkedDevicesBase64URL.decode(source.linkedDevicesHostKey!))
        do { _ = try await identities.loadAsync(hostKey: host); XCTFail("Removed credential survived") }
        catch { XCTAssertEqual(error as? LinkedDevicesStorageError, .missing) }
        XCTAssertEqual(connector.connectCount, 0)
        XCTAssertEqual(storage.gate.mainThreadReadCount, 0)
    }

    func testHostIdentityChangeDuringCredentialLoadRejectsStaleCredential() async throws {
        let storage = GatedRuntimeCredentialStorage()
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let source = try credentialSource(identities, seed: 0x95)
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector)
        defer { storage.gate.resume(); runtime.synchronize([]) }
        storage.gate.pause()
        runtime.synchronize([source])
        try await waitUntil { storage.gate.readCount == 1 }
        var changed = source
        changed.linkedDevicesHostKey = LinkedDevicesBase64URL.encode(Data(repeating: 0x96, count: 32))
        runtime.synchronize([changed])
        storage.gate.resume()
        let host = try XCTUnwrap(LinkedDevicesBase64URL.decode(source.linkedDevicesHostKey!))
        _ = try await identities.loadAsync(hostKey: host)
        XCTAssertEqual(runtime.status(for: source.id), .identityChanged)
        XCTAssertEqual(connector.connectCount, 0)
    }

    func testBackgroundDuringCredentialLoadCancelsStart() async throws {
        let storage = GatedRuntimeCredentialStorage()
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let source = try credentialSource(identities, seed: 0x97)
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector)
        defer { storage.gate.resume(); runtime.synchronize([]) }
        storage.gate.pause()
        runtime.synchronize([source])
        try await waitUntil { storage.gate.readCount == 1 }
        runtime.setForeground(false)
        storage.gate.resume()
        let host = try XCTUnwrap(LinkedDevicesBase64URL.decode(source.linkedDevicesHostKey!))
        _ = try await identities.loadAsync(hostKey: host)
        XCTAssertEqual(runtime.status(for: source.id), .suspended)
        XCTAssertEqual(connector.connectCount, 0)
    }

    func testForegroundAgainWhileOldCredentialLoadIsPendingOnlyConnectsNewAttempt() async throws {
        let storage = GatedRuntimeCredentialStorage()
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let source = try credentialSource(identities, seed: 0x98)
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector,
                                           makeListener: { ImmediateLoopbackListener() })
        defer { storage.gate.resume(); runtime.synchronize([]) }
        storage.gate.pause()
        runtime.synchronize([source])
        try await waitUntil { storage.gate.readCount == 1 }
        runtime.setForeground(false)
        runtime.setForeground(true)
        storage.gate.releaseOne()
        try await waitUntil { storage.gate.readCount == 2 }
        XCTAssertEqual(connector.connectCount, 0, "the retired read cannot start the old attempt")
        storage.gate.resume()
        try await waitUntil { runtime.status(for: source.id).isConnected }
        XCTAssertEqual(connector.connectCount, 1)
    }

    func testEndpointChangeDuringCredentialLoadRetiresOldAttempt() async throws {
        let storage = GatedRuntimeCredentialStorage()
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let source = try credentialSource(identities, seed: 0x9D)
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector,
                                           makeListener: { ImmediateLoopbackListener() })
        defer { storage.gate.resume(); runtime.synchronize([]) }
        storage.gate.pause()
        runtime.synchronize([source])
        try await waitUntil { storage.gate.readCount == 1 }
        var changed = source
        changed.url = try XCTUnwrap(URL(string: "http://localhost:44999/chat/"))
        runtime.synchronize([changed])
        storage.gate.releaseOne()
        try await waitUntil { storage.gate.readCount == 2 }
        XCTAssertEqual(connector.connectCount, 0, "the retired endpoint cannot use a late credential")
        storage.gate.resume()
        try await waitUntil { runtime.status(for: source.id).isConnected }
        XCTAssertEqual(connector.connectCount, 1)
    }

    func testMissingCorruptAndFailedCredentialsFailClosedWithoutBorrowingAnotherSource() async throws {
        let storage = GatedRuntimeCredentialStorage(failingHostKey: Data(repeating: 0x9C, count: 32))
        let identities = LinkedDevicesIdentityStore(storage: storage)
        let valid = try credentialSource(identities, seed: 0x99)
        let missing = try credentialSource(identities, seed: 0x9A)
        let corrupt = try credentialSource(identities, seed: 0x9B)
        let failed = try credentialSource(identities, seed: 0x9C)
        try identities.remove(hostKey: Data(repeating: 0x9A, count: 32))
        try storage.write(Data("invalid".utf8), account: LinkedDevicesIdentityStore.account(hostKey: Data(repeating: 0x9B, count: 32)))
        let connector = CountingRuntimeTestConnector()
        let runtime = LinkedDevicesRuntime(identities: identities, connector: connector,
                                           makeListener: { ImmediateLoopbackListener() })
        defer { runtime.synchronize([]) }
        runtime.synchronize([valid, missing, corrupt, failed])
        try await waitUntil {
            runtime.status(for: valid.id).isConnected &&
            runtime.status(for: missing.id) != .connecting && runtime.status(for: corrupt.id) != .connecting &&
            runtime.status(for: failed.id) != .connecting
        }
        XCTAssertEqual(connector.connectCount, 1)
        XCTAssertEqual(runtime.status(for: missing.id), .failed(LinkedDevicesRuntime.safeMessage(LinkedDevicesStorageError.missing)))
        XCTAssertEqual(runtime.status(for: corrupt.id), .failed(LinkedDevicesRuntime.safeMessage(LinkedDevicesStorageError.corrupt)))
        XCTAssertEqual(runtime.status(for: failed.id), .failed(LinkedDevicesRuntime.safeMessage(LinkedDevicesStorageError.unavailable(-1))))
        XCTAssertEqual(connector.hostKeys, [Data(repeating: 0x99, count: 32)])
        XCTAssertEqual(storage.gate.mainThreadReadCount, 0)
    }
}

extension LinkedDevicesRuntimeTests {
    func testOwnedButIneligibleCredentialCompletionReleasesReservationAndCanRestart() async throws {
        for change in ["url", "kind", "host", "cancelled"] {
            let storage = GatedRuntimeCredentialStorage()
            let identities = LinkedDevicesIdentityStore(storage: storage)
            let source = try credentialSource(identities, seed: 0xA1)
            let connector = CountingRuntimeTestConnector()
            let runtime = LinkedDevicesRuntime(identities: identities, connector: connector,
                                               makeListener: { ImmediateLoopbackListener() })
            storage.gate.pause()
            defer { storage.gate.resume(); runtime.synchronize([]) }
            runtime.synchronize([source])
            try await waitUntil { storage.gate.readCount == 1 }
            let token = try XCTUnwrap(runtime.pendingStartToken(for: source.id))
            // Deliver an owned completion whose captured source snapshot no
            // longer matches, without another lifecycle callback clearing it.
            var expected = source
            switch change {
            case "url": expected.url = try XCTUnwrap(URL(string: "http://localhost:44998/changed/"))
            case "kind": expected.kind = .hub
            case "host": expected.linkedDevicesHostKey = LinkedDevicesBase64URL.encode(Data(repeating: 0xA2, count: 32))
            default: break
            }
            XCTAssertFalse(runtime.revalidatePendingStart(sourceID: source.id, token: token, expected: expected,
                                                          cancelled: change == "cancelled"), change)
            XCTAssertNil(runtime.pendingStartToken(for: source.id), change)
            XCTAssertEqual(runtime.status(for: source.id), .offline, change)
            XCTAssertEqual(connector.connectCount, 0)
            runtime.synchronize([source])
            let replacement = try XCTUnwrap(runtime.pendingStartToken(for: source.id))
            XCTAssertNotEqual(replacement, token)
            XCTAssertFalse(runtime.revalidatePendingStart(sourceID: source.id, token: token, expected: expected,
                                                          cancelled: false))
            XCTAssertEqual(runtime.pendingStartToken(for: source.id), replacement,
                           "A stale callback cannot clear the replacement reservation")
            storage.gate.resume()
            try await waitUntil { runtime.status(for: source.id).isConnected }
            XCTAssertEqual(connector.connectCount, 1)
        }
    }
}

/// Linked device tools: the host's `GET /v1/capabilities` answer is the only
/// thing that can enable the WebMCP bridge for a linked source.
extension LinkedDevicesRuntimeTests {
    private func capabilities(_ json: String) -> LinkedDevicesHostCapabilities {
        LinkedDevicesHostCapabilities.parse(Data(json.utf8))
    }

    func testCapabilityParsingRequiresTheLiteralTrueAtTheDocumentedPath() {
        XCTAssertTrue(capabilities(#"{"linked_devices":{"active":true,"device_tools":true}}"#).deviceTools)
        XCTAssertTrue(capabilities(#"{"other":1,"linked_devices":{"device_tools":true,"future":{"x":[1]}}}"#).deviceTools,
                      "unknown fields are ignored")
        for body in [
            #"{"linked_devices":{"active":true,"device_tools":false}}"#,
            #"{"linked_devices":{"active":true}}"#,
            #"{"linked_devices":{"device_tools":1}}"#,
            #"{"linked_devices":{"device_tools":"true"}}"#,
            #"{"linked_devices":{"device_tools":null}}"#,
            #"{"linked_devices":{"device_tools":[true]}}"#,
            #"{"linked_devices":true}"#,
            #"{"linked_devices":[{"device_tools":true}]}"#,
            #"{"device_tools":true}"#,
            #"{"device_tools":true,"linked_devices":{}}"#,
            #"{"capabilities":{"linked_devices":{"device_tools":true}}}"#,
            #"[{"linked_devices":{"device_tools":true}}]"#,
            #"true"#, #"null"#, #"{"#, "",
        ] {
            XCTAssertFalse(capabilities(body).deviceTools, body)
        }
        let padding = String(repeating: " ", count: LinkedDevicesHostCapabilities.maximumResponseBytes)
        XCTAssertFalse(capabilities(#"{"linked_devices":{"device_tools":true}}"# + padding).deviceTools,
                       "an oversized answer is not trusted")
    }

    func testCapabilityRequestIsOriginRelativeToTheAdvertisedMountWithoutCredentials() throws {
        for (mount, path) in [("http://localhost:43300/chat/", "/chat/v1/capabilities"),
                              ("http://localhost:43300/", "/v1/capabilities"),
                              ("http://localhost:43300/a/b/?x=1#y", "/a/b/v1/capabilities")] {
            let request = try XCTUnwrap(LinkedDevicesHostCapabilities.request(mount: XCTUnwrap(URL(string: mount))))
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.absoluteString, "http://localhost:43300" + path, mount)
            XCTAssertEqual(request.allHTTPHeaderFields, ["Accept": "application/json"])
            XCTAssertNil(request.httpBody)
        }
    }

    private func transport(_ forwarder: CapabilityStubForwarder, mount: URL) -> WebRTCHubTransport {
        let authorization = PeerAuthorizationState(PeerAuthorization(
            peerID: "host", sessionID: "session", expiresAt: .distantFuture, scopePrefix: "/chat"))
        return WebRTCHubTransport(forwarder: forwarder, authorization: authorization, hubBaseURL: mount)
    }

    func testCapabilityProbeUsesOnlyThePinnedTransportAndTheMountedPath() async throws {
        let mount = try XCTUnwrap(URL(string: "http://localhost:43300/chat/"))
        let forwarder = CapabilityStubForwarder { _ in
            (200, Data(#"{"linked_devices":{"active":true,"device_tools":true}}"#.utf8))
        }
        let result = await LinkedDevicesHostCapabilities.resolve(over: transport(forwarder, mount: mount), mount: mount,
                                                                 retryDelays: [])
        XCTAssertEqual(result, LinkedDevicesHostCapabilities(deviceTools: true))
        let request = try XCTUnwrap(forwarder.requests.first)
        XCTAssertEqual(forwarder.requests.count, 1)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/chat/v1/capabilities")
        XCTAssertTrue(request.body.isEmpty)
        for name in ["Cookie", "Authorization", "Origin"] {
            XCTAssertTrue(request.header.values(name).isEmpty, name)
        }
    }

    func testCapabilityProbeTreatsAnswersAsDefinitiveAndOnlyRetriesTransportFailures() async throws {
        let mount = try XCTUnwrap(URL(string: "http://localhost:43300/chat/"))
        let yes = Data(#"{"linked_devices":{"device_tools":true}}"#.utf8)
        func run(_ respond: @escaping @Sendable (Int) throws -> (Int, Data)) async
            -> (LinkedDevicesHostCapabilities?, Int) {
            let forwarder = CapabilityStubForwarder(respond)
            let result = await LinkedDevicesHostCapabilities.resolve(
                over: transport(forwarder, mount: mount), mount: mount, retryDelays: [.milliseconds(1)])
            return (result, forwarder.requests.count)
        }
        // An older host (404), a scope denial (403) and a non-true answer end the probe at once.
        let notFound = await run { _ in (404, Data("not found".utf8)) }
        XCTAssertEqual(notFound.0, .unsupported)
        XCTAssertEqual(notFound.1, 1)
        let denied = await run { _ in (403, Data()) }
        XCTAssertEqual(denied.0, .unsupported)
        XCTAssertEqual(denied.1, 1)
        let notTrue = await run { _ in (200, Data(#"{"linked_devices":{"device_tools":"true"}}"#.utf8)) }
        XCTAssertEqual(notTrue.0, .unsupported)
        XCTAssertEqual(notTrue.1, 1)
        let garbage = await run { _ in (200, Data("<html>".utf8)) }
        XCTAssertEqual(garbage.0, .unsupported)
        let oversized = await run { _ in (200, Data(repeating: 0, count: 65 * 1024)) }
        XCTAssertEqual(oversized.0, .unsupported)
        XCTAssertEqual(oversized.1, 1)
        let overflow = await run { _ in throw PeerWireError.responseBufferOverflow }
        XCTAssertEqual(overflow.0, .unsupported)
        XCTAssertEqual(overflow.1, 1)
        // A server error is retried once and the later answer wins.
        let recovered = await run { attempt in attempt == 1 ? (503, Data()) : (200, yes) }
        XCTAssertEqual(recovered.0, LinkedDevicesHostCapabilities(deviceTools: true))
        XCTAssertEqual(recovered.1, 2)
        // No answer at all is "unknown", never a grant.
        let unreachable = await run { _ in throw LinkedDevicesUnavailable(message: "offline") }
        XCTAssertNil(unreachable.0)
        XCTAssertEqual(unreachable.1, 2)
    }

    func testColdHostDoesNotAdvertiseWhileItsFirstAnswerIsPending() async throws {
        let resolver = ScriptedCapabilityResolver(answers: [nil], holdIndex: 1)
        let (runtime, _, source) = try await connectedRuntime(
            seed: 0x90, grace: .seconds(60), capabilityResolver: { await resolver.resolve($0, $1) })
        defer { resolver.release(); runtime.synchronize([]) }
        try await waitUntil { resolver.callCount == 1 }
        XCTAssertTrue(runtime.mayResolveInitialDeviceTools(for: source))
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source), "connected alone enables nothing")
        resolver.release()
        try await waitUntil { !runtime.mayResolveInitialDeviceTools(for: source) }
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source))
    }

    func testNoAnswerKeepsLastAdvertisementButDefinitiveNoRemovesIt() async throws {
        let yes = LinkedDevicesHostCapabilities(deviceTools: true)
        let resolver = ScriptedCapabilityResolver(answers: [yes, nil, .unsupported], holdIndex: 3)
        let (runtime, _, source) = try await connectedRuntime(
            seed: 0x91, grace: .seconds(60), capabilityResolver: { await resolver.resolve($0, $1) })
        defer { resolver.release(); runtime.synchronize([]) }
        try await waitUntil { runtime.advertisesDeviceTools(for: source) }
        XCTAssertEqual(resolver.mounts, [source.url], "asked over the source's own mount")

        runtime.reconnectNow(source.id)
        try await waitUntil { resolver.callCount == 2 && runtime.status(for: source.id).isConnected }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(runtime.advertisesDeviceTools(for: source), "no answer leaves the pinned host's last answer alone")
        runtime.reconnectNow(source.id)
        try await waitUntil { resolver.callCount == 3 && runtime.status(for: source.id).isConnected }
        XCTAssertTrue(runtime.advertisesDeviceTools(for: source), "keep that answer while the next probe is pending")
        XCTAssertFalse(runtime.mayResolveInitialDeviceTools(for: source), "a known host must not gate a new page on probing")
        resolver.release()
        try await waitUntil { runtime.capabilities[source.id] == .unsupported }
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source), "a definitive no disables tools")
    }

    func testRepeatedCapability401BacksOffUntilConnectionIsStable() async throws {
        let clock = RuntimeTestClock()
        var delays: [UInt64] = []
        let (runtime, connector, source) = try await connectedRuntime(
            seed: 0x99, grace: .seconds(60), clock: clock,
            sleepBeforeRetry: { delay in
                delays.append(delay)
                clock.now += .nanoseconds(Int64(delay))
            }, capabilityResolver: { transport, mount in
                await LinkedDevicesHostCapabilities.resolve(over: transport, mount: mount, retryDelays: [])
            })
        defer { runtime.synchronize([]) }

        let expectedSeconds: [UInt64] = [1, 2, 4, 8, 16, 30, 30, 1]
        for (index, seconds) in expectedSeconds.enumerated() {
            try await waitUntil { connector.connectCount == index + 1 && connector.channel?.isOpen == true &&
                connector.channel?.sentFrames.count == 1 }
            let channel = try XCTUnwrap(connector.channel)
            let probe = try XCTUnwrap(channel.sentFrames.first)
            XCTAssertEqual(probe.path, "/chat/v1/capabilities")
            // Time spent waiting to retry must not count as connected time.
            clock.now += index == expectedSeconds.count - 1 ? .seconds(30) : .seconds(1)
            try channel.deliver(PeerFrame(type: .responseStart, id: probe.id, status: 401))
            try await waitUntil { delays.count == index + 1 }
            XCTAssertEqual(delays.last, seconds * 1_000_000_000)
            XCTAssertFalse(channel.isOpen)
            XCTAssertEqual(connector.closeCount, index + 1)
            XCTAssertNotEqual(runtime.status(for: source.id), .revoked)
        }
    }

    func testCapability401ReconnectsAndRequiresFreshAdvertisement() async throws {
        let yes = LinkedDevicesHostCapabilities(deviceTools: true)
        let firstProbe = RuntimeLockedFlag()
        let (runtime, connector, source) = try await connectedRuntime(
            seed: 0x98, grace: .seconds(60), capabilityResolver: { transport, mount in
                if !firstProbe.value { firstProbe.set(); return yes }
                return await LinkedDevicesHostCapabilities.resolve(over: transport, mount: mount, retryDelays: [])
            })
        defer { runtime.synchronize([]) }
        try await waitUntil { runtime.advertisesDeviceTools(for: source) }

        runtime.reconnectNow(source.id)
        try await waitUntil { connector.connectCount == 2 && connector.channel?.sentFrames.count == 1 }
        let rejectedChannel = try XCTUnwrap(connector.channel)
        let rejectedProbe = try XCTUnwrap(rejectedChannel.sentFrames.first)
        XCTAssertEqual(rejectedProbe.path, "/chat/v1/capabilities")
        XCTAssertTrue(runtime.advertisesDeviceTools(for: source), "an ordinary reconnect keeps the last answer")
        connector.rejectNextHandshake(with: .expired)
        try rejectedChannel.deliver(PeerFrame(type: .responseStart, id: rejectedProbe.id, status: 401))
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source))
        XCTAssertFalse(rejectedChannel.isOpen)

        // The runtime automatically retries; a transient handshake failure is not revocation.
        try await waitUntil { connector.connectCount == 3 && runtime.pendingStartToken(for: source.id) != nil }
        XCTAssertNil(runtime.capabilities[source.id])
        XCTAssertNotEqual(runtime.status(for: source.id), .revoked)
        runtime.reconnectNow(source.id)
        try await waitUntil { connector.connectCount == 4 && connector.channel?.isOpen == true &&
            connector.channel?.sentFrames.count == 1 }
        let replacement = try XCTUnwrap(connector.channel)
        let freshProbe = try XCTUnwrap(replacement.sentFrames.first)
        XCTAssertEqual(freshProbe.path, "/chat/v1/capabilities")
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source), "a verified reconnect alone cannot restore tools")
        try replacement.deliver(PeerFrame(type: .responseStart, id: freshProbe.id, status: 200))
        try replacement.deliver(PeerFrame(type: .responseBody, id: freshProbe.id,
                                          body: Data(#"{"linked_devices":{"device_tools":true}}"#.utf8)))
        try replacement.deliver(PeerFrame(type: .responseEnd, id: freshProbe.id))
        try await waitUntil { runtime.advertisesDeviceTools(for: source) }
        XCTAssertEqual(rejectedChannel.sentFrames.filter { $0.type == .request }.count, 1)
    }

    func testSameHostFlagSurvivesOfflineAndTheNextProbe() async throws {
        let yes = LinkedDevicesHostCapabilities(deviceTools: true)
        let resolver = ScriptedCapabilityResolver(answers: [yes, yes], holdIndex: 2)
        let (runtime, _, source) = try await connectedRuntime(
            seed: 0x94, grace: .milliseconds(30), capabilityResolver: { await resolver.resolve($0, $1) })
        defer { resolver.release(); runtime.synchronize([]) }
        try await waitUntil { runtime.advertisesDeviceTools(for: source) }

        runtime.setForeground(false)
        try await waitUntil { runtime.status(for: source.id) == .suspended }
        XCTAssertTrue(runtime.advertisesDeviceTools(for: source))

        runtime.setForeground(true)
        try await waitUntil { resolver.callCount == 2 && runtime.status(for: source.id).isConnected }
        XCTAssertTrue(runtime.advertisesDeviceTools(for: source), "keep the answer during a same-scope probe")
        resolver.release()
    }

    func testStaleCapabilityAnswerCannotOverrideAReplacementConnection() async throws {
        let yes = LinkedDevicesHostCapabilities(deviceTools: true)
        let cases: [(UInt8, LinkedDevicesHostCapabilities, LinkedDevicesHostCapabilities)] = [
            (0x92, yes, .unsupported), (0x95, .unsupported, yes),
        ]
        for (seed, stale, current) in cases {
            let resolver = ScriptedCapabilityResolver(answers: [stale, current], holdIndex: 1)
            let (runtime, _, source) = try await connectedRuntime(
                seed: seed, grace: .seconds(60), capabilityResolver: { await resolver.resolve($0, $1) })
            defer { resolver.release(); runtime.synchronize([]) }
            try await waitUntil { resolver.callCount == 1 }
            runtime.reconnectNow(source.id)
            try await waitUntil { runtime.capabilities[source.id] == current }
            resolver.release()
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(runtime.capabilities[source.id], current, "the retired connection cannot override the new answer")
        }
    }

    func testEndpointAndIdentityChangesClearTheAdvertisement() async throws {
        let resolver = ScriptedCapabilityResolver(answers: [LinkedDevicesHostCapabilities(deviceTools: true)], holdIndex: 2)
        let (runtime, _, source) = try await connectedRuntime(
            seed: 0x96, grace: .seconds(60), capabilityResolver: { await resolver.resolve($0, $1) })
        defer { resolver.release(); runtime.synchronize([]) }
        try await waitUntil { runtime.advertisesDeviceTools(for: source) }

        var moved = source
        moved.url = source.url.appendingPathComponent("new-mount", isDirectory: true)
        XCTAssertFalse(runtime.advertisesDeviceTools(for: moved), "a new browser snapshot cannot borrow the old mount's answer")
        runtime.synchronize([moved])
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source))
        XCTAssertNil(runtime.capabilities[source.id])
        try await waitUntil { resolver.callCount == 2 }
        XCTAssertFalse(runtime.advertisesDeviceTools(for: moved))
        resolver.release()
        try await waitUntil { runtime.advertisesDeviceTools(for: moved) }

        var replaced = moved
        replaced.linkedDevicesHostKey = LinkedDevicesBase64URL.encode(Data(repeating: 0x97, count: 32))
        XCTAssertFalse(runtime.advertisesDeviceTools(for: replaced), "a new key cannot borrow the old key's answer")
        runtime.synchronize([replaced])
        XCTAssertEqual(runtime.status(for: source.id), .identityChanged)
        XCTAssertFalse(runtime.advertisesDeviceTools(for: moved))
        XCTAssertNil(runtime.capabilities[source.id])
    }

    func testRemovingTheSourceDropsItsAdvertisement() async throws {
        let resolver = ScriptedCapabilityResolver(answers: [LinkedDevicesHostCapabilities(deviceTools: true)])
        let (runtime, _, source) = try await connectedRuntime(
            seed: 0x93, grace: .seconds(60), capabilityResolver: { await resolver.resolve($0, $1) })
        defer { runtime.synchronize([]) }
        try await waitUntil { runtime.advertisesDeviceTools(for: source) }
        runtime.synchronize([])
        XCTAssertFalse(runtime.advertisesDeviceTools(for: source))
        XCTAssertNil(runtime.capabilities[source.id])
    }
}

private final class ScriptedCapabilityResolver: @unchecked Sendable {
    private let lock = NSLock()
    private let answers: [LinkedDevicesHostCapabilities?]
    private let holdIndex: Int?
    private var calls: [URL] = []
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(answers: [LinkedDevicesHostCapabilities?], holdIndex: Int? = nil) {
        self.answers = answers
        self.holdIndex = holdIndex
    }

    var callCount: Int { lock.withLock { calls.count } }
    var mounts: [URL] { lock.withLock { calls } }
    func release() {
        let pending = lock.withLock {
            released = true
            defer { waiter = nil }
            return waiter
        }
        pending?.resume()
    }

    func resolve(_ transport: any HubTransport, _ mount: URL) async -> LinkedDevicesHostCapabilities? {
        let index = lock.withLock { calls.append(mount); return calls.count }
        if index == holdIndex {
            // Ignore cancellation to exercise the runtime's generation checks.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock {
                    if released { return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        return answers[min(index, answers.count) - 1]
    }
}

private final class CapabilityStubForwarder: PeerHTTPForwarding, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [PeerHTTPRequest] = []
    private let respond: @Sendable (Int) throws -> (Int, Data)

    init(_ respond: @escaping @Sendable (Int) throws -> (Int, Data)) { self.respond = respond }

    var requests: [PeerHTTPRequest] { lock.withLock { seen } }

    func forward(_ request: PeerHTTPRequest, headTimeout: TimeInterval?) async throws -> PeerHTTPResponse {
        let attempt = lock.withLock { seen.append(request); return seen.count }
        let (status, body) = try respond(attempt)
        return PeerHTTPResponse(status: status, header: PeerHeader(), body: .fixed([body]), cancel: {})
    }
}
