import Network
import SwiftUI
import WebKit
import XCTest
@testable import TermLLM

@MainActor
final class LiveHangUpTests: XCTestCase {
    private func makeWebView(configure: ((URL, WKUserContentController) -> Void)? = nil) async throws -> WKWebView {
        let server = try LoopbackServer()
        addTeardownBlock { server.stop() }
        let url = try await server.start()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(
            source: LiveHangUp.userScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configure?(url, configuration.userContentController)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        let waiter = HangUpNavigationWaiter()
        view.navigationDelegate = waiter
        view.load(URLRequest(url: url))
        try await waiter.wait()
        return view
    }

    private func js(_ view: WKWebView, _ body: String) async throws -> Any? {
        try await view.callAsyncJavaScript(body, contentWorld: .page)
    }

    private func clicks(_ view: WKWebView) async throws -> Int? {
        try await js(view, "return window.clicks") as? Int
    }

    func testStopsAnActiveCallAndIgnoresAPageWithoutOne() async throws {
        let view = try await makeWebView()
        let result = try await js(view, "return window.__termLLMLiveHangUp.request(false)") as? String
        XCTAssertEqual(result, "stopped")
        let clicked = try await clicks(view)
        XCTAssertEqual(clicked, 1)

        _ = try await js(view, "document.querySelector('section').remove()")
        let idle = try await js(view, "return window.__termLLMLiveHangUp.request(false)") as? String
        XCTAssertEqual(idle, "idle")
        let composer = try await js(view, """
            document.body.insertAdjacentHTML('beforeend', '<button aria-label="Stop live voice">■</button>');
            document.querySelector('[aria-label="Stop live voice"]').onclick = () => window.clicks++;
            return window.__termLLMLiveHangUp.request(false);
            """) as? String
        XCTAssertEqual(composer, "stopped", "falls back to the composer's live button")
        let total = try await clicks(view)
        XCTAssertEqual(total, 2)
    }

    func testDeferredHangUpWaitsForTheToolResultUpload() async throws {
        let view = try await makeWebView()
        let pending = try await js(view, "return window.__termLLMLiveHangUp.request(true)") as? String
        XCTAssertEqual(pending, "pending")
        _ = try await js(view, "await fetch('/v1/live/sessions/live-1/events', { method: 'POST' })")
        try await Task.sleep(for: .milliseconds(300))
        let early = try await clicks(view)
        XCTAssertEqual(early, 0, "unrelated requests must not end the call")

        _ = try await js(view, "await fetch('/v1/live/sessions/live-1/tool_calls/req-1/result', { method: 'POST' })")
        for _ in 0..<50 {
            if try await clicks(view) == 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let clicked = try await clicks(view)
        XCTAssertEqual(clicked, 1)
        let flushed = try await js(view, "return window.__termLLMLiveHangUp.flush()") as? String
        XCTAssertEqual(flushed, "idle", "already stopped")
    }

    func testFlushEndsACallWhoseResultNeverArrived() async throws {
        let view = try await makeWebView()
        let idle = try await js(view, "return window.__termLLMLiveHangUp.flush()") as? String
        XCTAssertEqual(idle, "idle", "nothing pending")
        let none = try await clicks(view)
        XCTAssertEqual(none, 0)
        _ = try await js(view, "return window.__termLLMLiveHangUp.request(true)")
        let flushed = try await js(view, "return window.__termLLMLiveHangUp.flush()") as? String
        XCTAssertEqual(flushed, "stopped")
        let clicked = try await clicks(view)
        XCTAssertEqual(clicked, 1)
    }

    func testCancelDisarmsBothTheUploadObserverAndGraceFlush() async throws {
        let view = try await makeWebView()
        _ = try await js(view, "return window.__termLLMLiveHangUp.request(true)")
        let cancelled = try await js(view, "return window.__termLLMLiveHangUp.cancel()") as? String
        XCTAssertEqual(cancelled, "idle")
        _ = try await js(view, "await fetch('/v1/live/sessions/live-1/tool_calls/req-1/result', { method: 'POST' })")
        // Barrier behind resource-observer delivery, rather than inferring
        // cancellation just from the synchronous cancel() return value.
        _ = try await js(view, "await new Promise(resolve => setTimeout(resolve, 300))")
        let clicked = try await clicks(view)
        XCTAssertEqual(clicked, 0, "a retired handover must not react to a later upload")
        let flushed = try await js(view, "return window.__termLLMLiveHangUp.flush()") as? String
        XCTAssertEqual(flushed, "idle")
        let afterFlush = try await clicks(view)
        XCTAssertEqual(afterFlush, 0)

        _ = try await js(view, "return window.__termLLMLiveHangUp.request(true)")
        _ = try await js(view, "return window.__termLLMLiveHangUp.flush()")
        let fresh = try await clicks(view)
        XCTAssertEqual(fresh, 1, "cancellation must not disable a future handover")
    }

    /// Real WebKit -> WebMCP -> media_add -> native playback notification ->
    /// result upload -> page Stop. Audio itself is a test double here; the
    /// separate engine-transfer suite exercises the real AVPlayer.
    func testMCPPodcastHandoverStopsVoiceWhileAnUnrelatedToolIsStillRunning() async throws {
        try await exercisePodcastHandover(keepLive: false)
    }

    #if os(iOS)
    func testMCPPodcastKeepsVoiceThroughUploadPauseAndResume() async throws {
        try await exercisePodcastHandover(keepLive: true)
    }
    #endif

    private func exercisePodcastHandover(keepLive: Bool) async throws {
        let engine = FakeListenEngine()
        let media = FakeMediaServer()
        let mediaURL = URL(string: "https://pod.example/handover.mp3")!
        media.serve(mediaURL, .init(body: mediaBody(128_000)))
        let listen = makeListen(engine: engine, server: media)
        let music = MusicPlayer(engine: FakeEngine(), defaults: isolatedDefaults())
        let center = NotificationCenter()
        Listen.connectToMusic(music, listen: listen, notificationCenter: center)
        let slowStarted = expectation(description: "unrelated tool started")
        let slow = HandoverToolGate()
        let registry = DeviceToolRegistry(tools: listen.tools + [
            DeviceTool(name: "slow", description: "Unrelated work held open") { _ in
                slowStarted.fulfill()
                await slow.wait()
                return DeviceToolResult(text: "slow finished")
            },
        ])
        var owner: BrowserView.Coordinator?
        let view = try await makeWebView { url, controller in
            #if os(iOS)
            if keepLive {
                controller.addUserScript(WKUserScript(source: Self.micFixture, injectionTime: .atDocumentStart,
                                                      forMainFrameOnly: true))
                controller.addUserScript(WKUserScript(source: LivePodcastMic.script(origin: NativeLogin.origin(for: url)),
                                                      injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
            #endif
            let browser = BrowserView(url: url, loading: .constant(false), canGoBack: .constant(false),
                                      loadError: .constant(nil), loginRequired: .constant(false),
                                      reloadCount: 0, backCount: 0, authenticatedCount: 0,
                                      scenePhase: .active, isSigningIn: false,
                                      onLoginRequired: {}, onRevealControls: {})
            let coordinator = browser.makeCoordinator()
            coordinator.syncDeviceTools(url: url, registry: registry, controller: controller)
            owner = coordinator
        }
        let coordinator = try XCTUnwrap(owner)
        coordinator.webView = view
        let token = center.addObserver(forName: .appWillStartPlayback, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { coordinator.appWillStartPlayback() }
        }
        defer {
            center.removeObserver(token)
            slow.open()
            listen.player.stop()
            coordinator.tearDown()
        }
        #if os(iOS)
        if keepLive {
            _ = try await js(view, "window.input = await navigator.mediaDevices.getUserMedia({audio: true}); return true")
            _ = listen.player.addCapture(mic: LivePodcastMic(view)) {
                (try? await view.evaluateJavaScript("window.__termLLMPodcastMic.available()") as? Bool) == true
            }
        }
        #endif
        _ = try await js(view, "window.slowResult = document.modelContext.executeTool('slow', {}); return true")
        await fulfillment(of: [slowStarted], timeout: 5)
        _ = try await js(view, """
            const result = await document.modelContext.executeTool('media_add', {
              items: [{ url: 'https://pod.example/handover.mp3', title: 'Handover fixture' }],
              position: 'now', download: 'never'
            });
            await fetch('/v1/live/sessions/live-1/tool_calls/play-1/result', { method: 'POST', body: result });
            return result;
            """)
        XCTAssertTrue(engine.playing)
        if keepLive {
            XCTAssertNil(coordinator.hangUpTask)
            engine.currentTime = 37
            _ = try await js(view, "window.feed(1); window.feed(8, true); return true")
            XCTAssertTrue(engine.playing, "silence and a click should not pause the podcast")
            for pass in 1...2 {
                _ = try await js(view, "window.feed(5); return true")
                for _ in 0..<50 where engine.playing { try await Task.sleep(for: .milliseconds(40)) }
                XCTAssertFalse(engine.playing, "speech should pause without a button, transcript or tool call")
                XCTAssertNil(listen.player.notice, "not an audio monitor failure")
                XCTAssertEqual(listen.player.position, 37)
                let state = try await js(view, "return [window.micRequests, window.closedMeters, window.input.track.readyState].join(',')") as? String
                XCTAssertEqual(state, "1,\(pass),live", "only the meter should close, never Live's microphone")
                _ = try await js(view, "return await document.modelContext.executeTool('media_control', { action: 'resume' })")
                XCTAssertTrue(engine.playing)
            }
            // Losing the meter is not a speech edge. Revoke the opt-in, not the microphone.
            _ = try await js(view, "window.input.track.dispatchEvent(new Event('mute')); return true")
            for _ in 0..<50 where engine.playing { try await Task.sleep(for: .milliseconds(40)) }
            XCTAssertFalse(engine.playing)
            XCTAssertFalse(listen.player.keepsLiveConnected)
            XCTAssertFalse(engine.alongsideLive)
            XCTAssertTrue(listen.player.canOfferLivePlayback)
            XCTAssertNotNil(listen.player.notice)
            let track = try await js(view, "return window.input.track.readyState") as? String
            XCTAssertEqual(track, "live")
            XCTAssertNil(coordinator.hangUpTask)
            let flushed = try await js(view, "return window.__termLLMLiveHangUp.flush()") as? String
            XCTAssertEqual(flushed, "idle", "not even a pending hang-up")
        } else {
            for _ in 0..<40 {
                if try await clicks(view) == 1 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let stopped = try await clicks(view)
        XCTAssertEqual(stopped, keepLive ? 0 : 1, "Only ordinary playback should end the call after upload")
        slow.open()
        _ = try await js(view, "return await window.slowResult")
    }

    #if os(iOS)
    // Use the production worklet in WebKit. Only the audio hardware/clock and
    // ports are doubles: no mic permissions, network transcription or buttons.
    private static let micFixture = """
    window.micRequests = window.closedMeters = 0;
    window.MediaDevices = class {
      async getUserMedia() {
        window.micRequests++;
        const track = Object.assign(new EventTarget(), {readyState: 'live', enabled: true, muted: false});
        return {track, getAudioTracks() { return [track]; }};
      }
    };
    // WebKit hands out a fresh wrapper after garbage collection.
    Object.defineProperty(navigator, 'mediaDevices', {get: () => new MediaDevices()});
    window.AudioContext = class {
      get currentTime() { return performance.now() / 1000; }
      async resume() {}
      async close() { window.closedMeters++; }
      audioWorklet = {addModule: async () => {}};
      createMediaStreamSource(stream) {
        if (stream !== window.input) throw Error('wrong stream');
        return {connect() {}, disconnect() {}};
      }
      // On a device, using the output stops the meter in the background.
      get destination() { throw Error('the meter must not use the audio output'); }
      createBiquadFilter() { return {frequency: {}, connect() {}}; }
    };
    window.AudioWorkletNode = class {
      constructor() {
        const port = this.port = {};
        class AudioWorkletProcessor { port = {postMessage(data) { port.onmessage({data}); }}; }
        const sampleRate = 48000;
        const registerProcessor = (_, Processor) => { window.processor = new Processor(); };
        \(LivePodcastMic.processor)
      }
      connect() {}
      disconnect() {}
    };
    window.feed = (frames, quiet = false) => {
      // 30 ms frames. A single loud frame then silence must not fire.
      const input = new Float32Array(frames * 1440);
      if (!quiet) for (let i = 0; i < input.length; i++) input[i] = 0.06 * Math.sin(2*Math.PI*200*i/48000);
      for (let i = 0; i < input.length; i += 128) {
        if (!processor.process([[input.subarray(i, i + 128)]])) break;
      }
    };
    """

    func testPodcastSharesEachLiveCallByDefaultAndPreservesPositionAndQueue() async throws {
        let engine = FakeListenEngine()
        let listen = makeListen(engine: engine)
        let player = listen.player
        let music = MusicPlayer(engine: FakeEngine(), defaults: isolatedDefaults())
        let center = NotificationCenter()
        var posts = 0
        let token = center.addObserver(forName: .appWillStartPlayback, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { posts += 1 }
        }
        defer { center.removeObserver(token) }
        Listen.connectToMusic(music, listen: listen, notificationCenter: center)
        let capture = player.addCapture { true }
        XCTAssertFalse(player.keepsLiveConnected)
        let items = try await listen.add([draft("first"), draft("second")], placement: .now, download: .never)
        XCTAssertTrue(engine.alongsideLive)
        engine.currentTime = 123
        player.pause()
        XCTAssertFalse(engine.playing)
        XCTAssertEqual(listen.store.item(items[0].id)?.position, 123)
        try await player.resume()
        XCTAssertTrue(engine.playing)
        XCTAssertEqual(engine.loads.count, 1)
        XCTAssertEqual(player.currentID, items[0].id)
        XCTAssertEqual(listen.store.upNext.map(\.id), items.map(\.id))
        XCTAssertEqual(posts, 0)
        player.removeCapture(capture)
        XCTAssertFalse(engine.playing)
        XCTAssertFalse(engine.alongsideLive)
        XCTAssertFalse(player.canOfferLivePlayback)
        _ = player.addCapture { true }
        try await player.resume()
        XCTAssertTrue(player.keepsLiveConnected, "the next call is shared too")
        XCTAssertEqual(posts, 0)
        player.allowsLivePlayback = false
        XCTAssertFalse(engine.playing)
        XCTAssertFalse(player.keepsLiveConnected)
        try await player.resume()
        XCTAssertTrue(engine.playing)
        XCTAssertFalse(player.keepsLiveConnected)
        XCTAssertEqual(posts, 1, "turned off in Settings: normal handover")
    }

    func testLivePlaybackSettingPersists() {
        let defaults = isolatedDefaults()
        let player = makeListen(defaults: defaults).player
        XCTAssertTrue(player.allowsLivePlayback)
        player.allowsLivePlayback = false
        XCTAssertFalse(makeListen(defaults: defaults).player.allowsLivePlayback)
    }

    func testPauseWhileCheckingForALiveCallWins() async throws {
        let engine = FakeListenEngine()
        let listen = makeListen(engine: engine)
        let player = listen.player
        _ = player.addCapture { [weak player] in player?.pause(); return true }
        _ = try await listen.add([draft("a")], placement: .now, download: .never)
        XCTAssertFalse(engine.playing)
        XCTAssertFalse(player.keepsLiveConnected)
    }

    /// Seen on an iPhone: the hang-up we ask for releases the microphone, then
    /// WebKit's session teardown interrupts our audio and never reports an end.
    func testPlaybackSurvivesItsOwnLiveHangUp() async throws {
        for interruptedFirst in [false, true] {
            let engine = FakeListenEngine()
            let listen = makeListen(engine: engine)
            let player = listen.player
            player.allowsLivePlayback = false
            player.handoverRetryDelays = [.milliseconds(5), .milliseconds(5), .milliseconds(5)]
            let capture = player.addCapture { true }
            _ = try await listen.add([draft("a")], placement: .now, download: .never)
            var announced = 0
            player.willStartPlayback = { announced += 1 }
            XCTAssertTrue(engine.muted, "silent until the call lets go, or the start is heard twice")
            // The first attempt finds the audio still held.
            engine.playErrors = [NSError(domain: NSOSStatusErrorDomain, code: 560557684)]
            if interruptedFirst {
                engine.send(.interrupted)
                XCTAssertNil(player.handoverRecovery, "wait for the call to let go of the audio")
                player.removeCapture(capture)
            } else {
                player.removeCapture(capture)
                engine.send(.interrupted)
            }
            XCTAssertEqual(player.status, .paused)
            engine.send(.interruptionEnded(shouldResume: false))
            await player.handoverRecovery?.value
            XCTAssertTrue(engine.playing)
            XCTAssertEqual(player.status, .playing)
            XCTAssertFalse(engine.muted)
            XCTAssertEqual(announced, 0, "recovering is not new playback and must not hang up again")
            // A second teardown interruption is recovered too.
            engine.send(.interrupted)
            await player.handoverRecovery?.value
            XCTAssertTrue(engine.playing)
        }
    }

    func testPlaybackUnderLiveIsNeverLeftMuted() async throws {
        let engine = FakeListenEngine()
        let listen = makeListen(engine: engine)
        let player = listen.player
        player.allowsLivePlayback = false
        player.handoverMuteLimit = .milliseconds(5)
        let capture = player.addCapture { true }
        _ = try await listen.add([draft("a")], placement: .now, download: .never)
        XCTAssertTrue(engine.muted)
        await player.handoverUnmute?.value
        XCTAssertFalse(engine.muted, "a call that never ends must not silence playback")

        player.handoverMuteLimit = .seconds(60)
        player.handoverSettleTime = .milliseconds(5)
        player.pause()
        try await player.resume()
        XCTAssertTrue(engine.muted)
        player.removeCapture(capture)
        await player.handoverUnmute?.value
        XCTAssertFalse(engine.muted, "no interruption came")

        // Interrupted under a call and then resumed by the listener after it.
        let next = player.addCapture { true }
        player.pause()
        try await player.resume()
        engine.send(.interrupted)
        player.pause()
        player.removeCapture(next)
        try await player.resume()
        XCTAssertFalse(engine.muted)
        XCTAssertTrue(engine.playing)
    }

    func testLiveHandoverRecoveryYieldsToPauseAndOtherInterruptions() async throws {
        let engine = FakeListenEngine()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = temporaryDirectory()
        let listen = Listen(store: ListenStore(fileURL: directory.appending(path: "l.json")), engine: engine,
                            cookies: FakeCookieJar(), server: { testServer }, downloadDirectory: directory,
                            defaults: isolatedDefaults(), now: { clock })
        let player = listen.player
        player.allowsLivePlayback = false
        player.handoverRetryDelays = [.milliseconds(5)]
        let capture = player.addCapture { true }
        _ = try await listen.add([draft("a")], placement: .now, download: .never)
        player.removeCapture(capture)
        engine.send(.interrupted)
        let recovery = player.handoverRecovery
        player.pause()
        await recovery?.value
        XCTAssertFalse(engine.playing, "the listener's pause wins")

        // Long after the hang-up it's someone else's interruption.
        try await player.resume()
        clock = clock.addingTimeInterval(ListenPlayer.liveHandoverWindow + 1)
        engine.send(.interrupted)
        XCTAssertNil(player.handoverRecovery)
        XCTAssertEqual(player.status, .paused)

        // And a later call ending must not restart what that interruption paused.
        let later = player.addCapture { true }
        player.removeCapture(later)
        XCTAssertNil(player.handoverRecovery)
        XCTAssertFalse(engine.playing)
    }

    func testLivePlaybackRejectsDictationAmbiguousAndReplacedCapture() async throws {
        let listen = makeListen()
        let player = listen.player
        let dictation = player.addCapture { false }
        _ = try await listen.add([draft("a")], placement: .now, download: .never)
        XCTAssertFalse(player.keepsLiveConnected)
        player.pause()
        let call = player.addCapture { true }
        XCTAssertFalse(player.canOfferLivePlayback)
        try await player.resume()
        XCTAssertFalse(player.keepsLiveConnected, "two microphones: no clear owner")
        player.pause()
        player.removeCapture(dictation)
        try await player.resume()
        XCTAssertTrue(player.keepsLiveConnected)
        _ = player.addCapture { [weak player] in
            // Simulate another web view opening its microphone while JS replies.
            _ = player?.addCapture { true }
            return true
        }
        XCTAssertFalse(player.keepsLiveConnected)
        player.removeCapture(call)
        try await player.resume()
        XCTAssertFalse(player.keepsLiveConnected)
    }

    func testAppleMusicStillEndsLiveDuringPodcastExperiment() async throws {
        let listen = makeListen()
        let music = MusicPlayer(engine: FakeEngine(), defaults: isolatedDefaults())
        let center = NotificationCenter()
        let end = expectation(description: "Music still requests hang-up")
        let token = center.addObserver(forName: .appWillStartPlayback, object: nil, queue: nil) { _ in end.fulfill() }
        defer { center.removeObserver(token) }
        Listen.connectToMusic(music, listen: listen, notificationCenter: center)
        _ = listen.player.addCapture { true }
        _ = try await listen.add([draft("episode")], placement: .now, download: .never)
        XCTAssertTrue(listen.player.keepsLiveConnected)
        try await music.play([track("1")])
        await fulfillment(of: [end], timeout: 1)
        XCTAssertFalse(listen.player.isPlaying)
        XCTAssertFalse(listen.player.keepsLiveConnected)
    }
    #endif

    func testStartingMusicOrAPodcastAnnouncesPlayback() async throws {
        let center = NotificationCenter()
        var posts = 0
        let token = center.addObserver(forName: .appWillStartPlayback, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { posts += 1 }
        }
        defer { center.removeObserver(token) }
        let engine = FakeListenEngine()
        let music = MusicPlayer(engine: FakeEngine(), defaults: isolatedDefaults())
        let listen = makeListen(engine: engine)
        Listen.connectToMusic(music, listen: listen, notificationCenter: center)
        try await music.play([track("1")])
        XCTAssertEqual(posts, 1)
        let items = try await listen.add([draft("a")], placement: .end, download: .never)
        try await listen.player.play(items[0].id)
        XCTAssertEqual(posts, 2)
    }
}

@MainActor
private final class HandoverToolGate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

/// In-process loopback HTTP server: serves the page and answers every other
/// request with an empty 200. Real HTTP, because WebKit records resource
/// timing (which the hang-up script watches) only for network loads.
private final class LoopbackServer: @unchecked Sendable {
    static let page = """
    <!doctype html><html><body>
    <section aria-label="Live voice" class="live-status live-status-listening">
      <button type="button" class="btn live-status-stop">Stop</button>
    </section>
    <script>
    window.clicks = 0;
    document.querySelector('.live-status-stop').onclick = () => window.clicks++;
    </script>
    </body></html>
    """

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LiveHangUpTests.LoopbackServer")

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Returns the page's URL once listening.
    func start() async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = HubTestBox(false)
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    guard !resumed.value else { return }
                    resumed.set(true)
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    guard !resumed.value else { return }
                    resumed.set(true)
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [queue] connection in
                connection.start(queue: queue)
                Self.receive(connection, accumulated: Data())
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://localhost:\(port)/ui/")!
    }

    func stop() { listener.cancel() }

    private static func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, complete, error in
            var bytes = accumulated
            if let data { bytes.append(data) }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if error == nil, !complete { receive(connection, accumulated: bytes) } else { connection.cancel() }
                return
            }
            let line = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).split(separator: " ")
            let isPage = line.count > 1 && line[1].hasPrefix("/ui")
            let body = Data((isPage ? page : "{}").utf8)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(isPage ? "text/html" : "application/json")\r\n" +
                "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

private final class HangUpNavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func wait() async throws {
        if let result { return try result.get() }
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
        } else {
            self.result = result
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }
}
