import Foundation
import Network

enum ServerAddress {
    static let demo = "https://demo.term-llm.com/"
    /// The public demo publishes a static Hub inventory (`/api/nodes`), not the
    /// direct-node `/v1` API, so it must be saved as a Hub connection.
    static let demoKind: HubConnection.Kind = .hub

    // URLSession’s -1009 doesn’t say whether the internet is down or only
    // this route is unavailable (including a possible privacy restriction).
    static var unreachableMessage: String {
        let message = "Couldn’t reach this server."
        #if os(iOS)
        return message + " If the server is on your local network, check that term-llm is allowed under Settings → Privacy & Security → Local Network."
        #else
        if #available(macOS 15, *) {
            return message + " If the server is on your local network, check that term-llm is allowed under System Settings → Privacy & Security → Local Network."
        }
        return message + " Check the server address and your network connection."
        #endif
    }

    static var localNetworkBlockedMessage: String {
        #if os(iOS)
        return "iOS is blocking term-llm from your local network. Allow term-llm under Settings → Privacy & Security → Local Network."
        #else
        return "macOS is blocking term-llm from your local network. Allow term-llm under System Settings → Privacy & Security → Local Network."
        #endif
    }

    /// URLSession reports a Local Network privacy block as -1009, like an outage.
    /// Only the failed path's unsatisfied reason tells them apart; CFNetwork
    /// attaches that path to the underlying error.
    static func isLocalNetworkBlocked(_ error: Error,
                                      pathIsDenied: (Any) -> Bool = ServerAddress.pathDeniesLocalNetwork) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain, error.code == URLError.notConnectedToInternet.rawValue else { return false }
        var next: NSError? = error
        for _ in 0..<4 {
            guard let current = next else { return false }
            if let path = current.userInfo["_NSURLErrorNWPathKey"], pathIsDenied(path) { return true }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    static func pathDeniesLocalNetwork(_ value: Any) -> Bool {
        guard let path = value as? nw_path_t else { return false }
        return nw_path_get_unsatisfied_reason(path) == nw_path_unsatisfied_reason_local_network_denied
    }

    static func parse(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              (scheme == "https" || (scheme == "http" && allowsLocalHTTP(host: host))),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let url = components.url else { return nil }
        // Normalize bare origins; preserve explicit prefixes and routes as entered.
        if components.path.isEmpty { components.path = "/" }
        return components.url ?? url
    }

    /// Browser entry point for a saved source. Ordinary input keeps the HTTPS
    /// policy; only a matching, validated, host-keyed source may use the app's
    /// HTTP loopback bridge on a physical iPhone.
    @MainActor
    static func browserURL(_ input: String, selectedConnection: HubConnection?) -> URL? {
        #if os(macOS)
        if let source = selectedConnection, source.isManagedLocalService {
            guard source.kind == .directNode, !source.isLinkedDevices,
                  source.needsKindReview != true,
                  HubConnectionStore.canonicalManagedLocalServiceURL(source.url.absoluteString) == source.url,
                  HubConnectionStore.canonicalManagedLocalServiceURL(input) == source.url else { return nil }
            return source.url
        }
        #endif
        guard let source = selectedConnection, source.isLinkedDevices else { return parse(input) }
        guard source.kind == .directNode, source.needsKindReview != true,
              let encodedKey = source.linkedDevicesHostKey,
              let hostKey = LinkedDevicesBase64URL.decode(encodedKey, maximumBytes: 32), hostKey.count == 32,
              HubConnectionStore.canonicalLinkedDevicesBridgeURL(source.url.absoluteString) == source.url,
              HubConnectionStore.canonicalLinkedDevicesBridgeURL(input) == source.url else { return nil }
        return source.url
    }

    static func allowsLocalHTTP(host: String) -> Bool {
        #if targetEnvironment(simulator)
        return host.lowercased() == "localhost"
        #elseif DEBUG && os(macOS)
        // Debug fixtures only: a Mac app otherwise keeps the HTTPS policy.
        return (PhoneHubFixture.isEnabled || HubFixture.isEnabled) && host.lowercased() == "localhost"
        #else
        return false
        #endif
    }

    /// A passkey session cookie for an `http` server can't be `Secure`. Only
    /// local-HTTP test hosts and the Mac's own managed loopback service, the
    /// only HTTP connection a release build can save, may use one.
    @MainActor
    static func allowsInsecureSessionCookie(for server: URL) -> Bool {
        guard server.scheme?.lowercased() == "http", let host = server.host else { return false }
        if allowsLocalHTTP(host: host) { return true }
        #if os(macOS)
        return HubConnectionStore.canonicalManagedLocalServiceURL(server.absoluteString) == server
        #else
        return false
        #endif
    }
}
