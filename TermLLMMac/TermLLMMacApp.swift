import AppKit
import Security
import SwiftUI

/// The native macOS client: the same Agents, Chat, Music and Podcasts as the
/// iPhone/iPad app, built on AppKit WebKit so Chat has microphone capture.
@main
struct TermLLMMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate

    init() {
        Listen.connectToMusic(MusicLibrary.shared.player, listen: .shared)
    }

    var body: some Scene {
        // One client window. Notification routing and voice/listen ownership
        // assume a single scene (NOTIFICATION-OWNERSHIP.md); unlike
        // WindowGroup, `Window` never offers New Window or window tabs.
        Window("term-llm", id: "main") {
            if MacLocalServiceBridge.isHostedTestRun {
                // The unit-test host is this app, with its defaults and
                // keychain: it must not open the developer's connections.
                Text("Running unit tests")
                    .frame(minWidth: 320, minHeight: 200)
            } else {
                ContentView()
                    .frame(minWidth: 820, minHeight: 560)
                    // Settings-style forms read like iPhone/iPad, not as two columns.
                    .formStyle(.grouped)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if UnsignedBuildNotice.isUnsigned { UnsignedBuildNotice() }
                    }
            }
        }
        .defaultSize(width: 1180, height: 800)
        // The selector identifies the destination. Never show a stale title
        // contributed by one of the retained, currently hidden native pages.
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            AppUpdateCommands(updates: AppUpdateController.shared)
            MacCommands(center: DesktopCommandCenter.shared, window: MacClientWindow.shared,
                        localService: MacLocalServiceBridge.shared)
        }
    }
}

/// An unsigned (`CODE_SIGNING_ALLOWED=NO`) build has no entitlements, so the
/// Keychain, sign-in and push all fail. Say so up front rather than letting
/// each connection report a sign-in failure nothing in the app can fix.
struct UnsignedBuildNotice: View {
    static let isUnsigned: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return true }
        return SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) == nil
    }()

    var body: some View {
        Label("Unsigned build: Keychain, sign-in and push won’t work. Run a signed build (see docs/MAC-SUPPORT.md).",
              systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(.yellow)
            .accessibilityIdentifier("unsigned-build-notice")
    }
}
