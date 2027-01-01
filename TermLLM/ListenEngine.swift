import AVFoundation
import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import UIKit
#endif
import WebKit

// The boundary between Listen and AVFoundation, MediaPlayer, and WebKit.
// Everything above these protocols (store, player, tools, views) is testable
// without real audio.

/// What the engine plays: a local file, the item's download in progress
/// (`transfer`), or a remote URL with the cookies the request may carry (only
/// for the connected term-llm server).
struct ListenSource: Equatable, Sendable {
    var url: URL
    var cookies: [HTTPCookie] = []
    var spoken = true
    /// Plays through the item's download, which fetches each byte once.
    var transfer: ListenTransfer?

    var isLocal: Bool { url.isFileURL }

    static func == (lhs: ListenSource, rhs: ListenSource) -> Bool {
        lhs.url == rhs.url && lhs.cookies == rhs.cookies && lhs.spoken == rhs.spoken && lhs.transfer === rhs.transfer
    }
}

enum ListenEngineEvent: Equatable, Sendable {
    /// About once a second while loaded.
    case tick
    case ended
    case failed(String)
    /// Another app or a call took the audio; playback was paused by iOS.
    case interrupted
    /// The interruption ended and iOS suggests resuming.
    case interruptionEnded(shouldResume: Bool)
    /// Headphones or another route went away; playback should pause.
    case outputLost
    /// How much of a stream is loaded, or whether it's stalled, changed.
    case buffer
}

@MainActor
protocol ListenEngine: AnyObject {
    var onEvent: (@MainActor (ListenEngineEvent) -> Void)? { get set }
    var currentTime: TimeInterval { get }
    var duration: TimeInterval? { get }
    /// For a stream: how far (media time) is loaded contiguously from the
    /// current position. Nil for local files or when unknown.
    var bufferedUntil: TimeInterval? { get }
    /// Playback was asked for but is waiting on the network.
    var isStalled: Bool { get }
    /// Prepares `source`, positioned at `startAt`; throws when it can't play.
    func load(_ source: ListenSource, startAt: TimeInterval) async throws
    var alongsideLive: Bool { get set }
    /// Plays silently, e.g. while an ending Live call still holds the audio.
    var muted: Bool { get set }
    func play(rate: Float) async throws
    func pause()
    func seek(to seconds: TimeInterval) async
    func setRate(_ rate: Float)
    /// Unloads and gives up the audio session.
    func stop()
}

/// Supplies the web view's cookies for requests to the connected server.
@MainActor
protocol ListenCookieJar {
    func cookies(for url: URL) async -> [HTTPCookie]
    func cookies(for url: URL, sourceID: UUID?) async -> [HTTPCookie]
}
extension ListenCookieJar {
    func cookies(for url: URL, sourceID: UUID?) async -> [HTTPCookie] { await cookies(for: url) }
}

@MainActor
struct WebKitCookieJar: ListenCookieJar {
    private let registry: HubCookieScopeRegistry
    init(registry: HubCookieScopeRegistry? = nil) { self.registry = registry ?? .shared }
    func cookies(for url: URL) async -> [HTTPCookie] {
        return await registry.cookies(for: url, sourceID: nil)
    }
    func cookies(for url: URL, sourceID: UUID?) async -> [HTTPCookie] {
        await registry.cookies(for: url, sourceID: sourceID)
    }

    /// RFC 6265 domain/path/secure matching, enough to pick the session cookie.
    nonisolated static func matching(_ cookies: [HTTPCookie], url: URL) -> [HTTPCookie] {
        guard let host = url.host()?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let secure = url.scheme?.lowercased() == "https"
        return cookies.filter { cookie in
            var domain = cookie.domain.lowercased()
            let domainMatches: Bool
            if domain.hasPrefix(".") {
                domain.removeFirst()
                domainMatches = host == domain || host.hasSuffix("." + domain)
            } else {
                domainMatches = host == domain
            }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathMatches = path == cookiePath || path.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
            let notExpired = cookie.expiresDate.map { $0 > Date() } ?? true
            return domainMatches && pathMatches && (secure || !cookie.isSecure) && notExpired
        }
    }
}

// MARK: - AVFoundation

#if os(iOS)
/// Injectable so session activation failures can be tested without real audio.
/// Called only from `ListenAudioSessionQueue`'s background queue.
protocol ListenAudioSession: AnyObject {
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     policy: AVAudioSession.RouteSharingPolicy, options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AVAudioSession: ListenAudioSession {}

/// Configures and (de)activates the audio session off the main thread: these
/// calls block on the system audio server and can stall the UI. One serial
/// queue keeps a stop followed quickly by a play in order.
// Sendability: the non-Sendable audio session is used only on queue after init.
// Injected sessions must not be accessed independently while owned by this queue.
final class ListenAudioSessionQueue: @unchecked Sendable {
    // Only touched on `queue`.
    private let session: any ListenAudioSession
    private let queue = DispatchQueue(label: "TermLLM.ListenAudioSession", qos: .userInitiated)

    init(session: any ListenAudioSession) {
        self.session = session
    }

    func activate(spoken: Bool, alongsideLive: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.activateNow(spoken: spoken, alongsideLive: alongsideLive)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Fire and forget: nothing waits on giving the session up.
    func deactivate() {
        queue.async { try? self.session.setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func activateNow(spoken: Bool, alongsideLive: Bool) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        if alongsideLive {
            // WebKit captures in its own process and session. Any session of ours
            // that doesn't mix (even the default one AVPlayer starts by itself)
            // interrupts it: the microphone mutes and the call's audio stops.
            try session.setCategory(.playback, mode: .default, policy: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
            return
        }
        let mode: AVAudioSession.Mode = spoken ? .spokenAudio : .default
        try session.setCategory(.playback, mode: mode, policy: .longFormAudio, options: [])
        do {
            try session.setActive(true, options: [])
        } catch {
            let error = error as NSError
            listenLog.notice("Audio activation refused domain=\(error.domain, privacy: .public) code=\(error.code)")
            guard error.domain == NSOSStatusErrorDomain,
                  error.code == AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue else { throw error }
            // A request arriving from a locked-screen voice conversation runs
            // in the background. iOS won't let it interrupt another audio
            // session there; retry cooperatively rather than refusing to play.
            try session.setCategory(.playback, mode: mode, policy: .longFormAudio, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        }
    }
}
#else
/// Mac apps have no audio session to configure or activate before playing.
final class ListenAudioSessionQueue: Sendable {
    func activate(spoken: Bool, alongsideLive: Bool = false) async throws {}
    func deactivate() {}
}
#endif

/// Coalesces arbitrary-thread KVO bursts *before* dispatching to the main queue.
/// One instance belongs to one loaded item; invalidation is permanent, so even
/// an observer already in flight cannot enqueue work for a replacement item.
/// Delivery reads the latest engine state rather than retaining KVO snapshots.
// Sendability: lock protects pending/invalidated. Immutable schedule enqueues
// asynchronously on main; only MainActor deliver() invokes onUpdate.
final class ListenBufferCallbackCoalescer: @unchecked Sendable {
    /// The scheduler must enqueue (not synchronously execute) on the main queue.
    typealias Scheduler = @Sendable (TimeInterval, DispatchWorkItem) -> Void
    static let updateInterval: TimeInterval = 0.25

    private let lock = NSLock()
    private let schedule: Scheduler
    private let onUpdate: @MainActor @Sendable () -> Void
    // Protected by `lock`. Keep the slot occupied until main-queue delivery,
    // including when the main queue is busy, rather than spawning more tasks.
    private var pending: DispatchWorkItem?
    private var invalidated = false

    init(schedule: @escaping Scheduler = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }, onUpdate: @escaping @MainActor @Sendable () -> Void) {
        self.schedule = schedule
        self.onUpdate = onUpdate
    }

    func request() {
        lock.withLock {
            guard !invalidated, pending == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated { self.deliver() }
            }
            pending = work
            schedule(Self.updateInterval, work)
        }
    }

    func invalidate() {
        lock.withLock {
            invalidated = true
            pending?.cancel()
            pending = nil
        }
    }

    @MainActor
    private func deliver() {
        let shouldDeliver = lock.withLock {
            guard !invalidated, pending != nil else { return false }
            pending = nil
            return true
        }
        if shouldDeliver { onUpdate() }
    }

    deinit { pending?.cancel() }
}

/// Mutated only by AVListenEngine on MainActor, then exclusively during
/// teardown. AVPlayer/NotificationCenter observation removal is thread-safe.
/// Deliberately not an actor-isolated deinit: the runtime's back-deployment
/// thunk aborts in TaskLocal::StopLookupScope when UIKit releases a hosting
/// view while an autorelease pool drains. This also keeps non-Sendable tokens
/// out of AVListenEngine's nonisolated deinit without weakening actor checks.
private final class ListenEngineObservers {
    let player: AVPlayer
    var timeObserver: Any?
    var itemObservers: [NSObjectProtocol] = []
    var sessionObservers: [NSObjectProtocol] = []
    var bufferCallbacks: ListenBufferCallbackCoalescer?
    var itemKeyValueObservers: [NSKeyValueObservation] = []

    init(player: AVPlayer) { self.player = player }

    deinit {
        bufferCallbacks?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        itemObservers.forEach(NotificationCenter.default.removeObserver)
        sessionObservers.forEach(NotificationCenter.default.removeObserver)
    }
}

@MainActor
final class AVListenEngine: ListenEngine {
    var onEvent: (@MainActor (ListenEngineEvent) -> Void)?

    private let player: AVPlayer
    private let audioSession: ListenAudioSessionQueue
    /// Bumped by every play, pause, and stop so a play that finishes
    /// activating after a later pause or stop doesn't start audio.
    private var playRequest = 0
    /// Set before loading: even if the previous episode owned the session,
    /// a failed first load during a call must not deactivate WebKit's audio.
    var alongsideLive = false {
        didSet { if alongsideLive { ownsAudioSession = false } }
    }
    private var ownsAudioSession = false
    var muted: Bool {
        get { player.isMuted }
        set { player.isMuted = newValue }
    }
    private let observations: ListenEngineObservers
    private var spoken = true
    private var isRemote = false
    /// The resource loader holds its delegate weakly.
    private var transfer: ListenTransfer?

    /// How long to wait for a stream to become playable.
    static let loadTimeout: Duration = .seconds(30)

    #if os(iOS)
    init(audioSession: any ListenAudioSession = AVAudioSession.sharedInstance(), player: AVPlayer = AVPlayer()) {
        self.player = player
        observations = ListenEngineObservers(player: player)
        self.audioSession = ListenAudioSessionQueue(session: audioSession)
        startObserving()
    }
    #else
    init(player: AVPlayer = AVPlayer()) {
        self.player = player
        observations = ListenEngineObservers(player: player)
        self.audioSession = ListenAudioSessionQueue()
        startObserving()
    }
    #endif

    private func startObserving() {
        player.automaticallyWaitsToMinimizeStalling = true
        observations.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 2),
                                                      queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onEvent?(.tick) }
        }
        #if os(iOS)
        let center = NotificationCenter.default
        observations.sessionObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                                   queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init)
            let reason = (info[AVAudioSessionInterruptionReasonKey] as? UInt).map(String.init) ?? "none"
            MainActor.assumeIsolated {
                listenLog.notice("Audio interruption type=\(type.map { String($0.rawValue) } ?? "none", privacy: .public) reason=\(reason, privacy: .public) resume=\(options?.contains(.shouldResume) ?? false) loaded=\(self?.player.currentItem != nil) rate=\(self?.player.rate ?? -1)")
                guard let self, self.player.currentItem != nil else { return }
                switch type {
                case .began: self.onEvent?(.interrupted)
                case .ended: self.onEvent?(.interruptionEnded(shouldResume: options?.contains(.shouldResume) ?? false))
                default: break
                }
            }
        })
        observations.sessionObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                                   queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                listenLog.notice("Audio route changed reason=\(reason.map { String($0.rawValue) } ?? "none", privacy: .public) rate=\(self?.player.rate ?? -1)")
                guard let self, self.player.currentItem != nil, reason == .oldDeviceUnavailable else { return }
                self.onEvent?(.outputLost)
            }
        })
        #endif
    }

    var currentTime: TimeInterval {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    var duration: TimeInterval? {
        guard let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    var bufferedUntil: TimeInterval? {
        guard isRemote, let item = player.currentItem else { return nil }
        let now = player.currentTime().seconds
        guard now.isFinite else { return nil }
        // The loaded range that covers the playhead (allow a little slack
        // right after a seek, before data for the exact spot arrives).
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds, end = range.end.seconds
            guard start.isFinite, end.isFinite else { continue }
            if start <= now + 1, end >= now { return end }
        }
        return now
    }

    var isStalled: Bool {
        player.currentItem != nil && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    func load(_ source: ListenSource, startAt: TimeInterval) async throws {
        spoken = source.spoken
        isRemote = !source.isLocal
        let asset: AVURLAsset
        if let transfer = source.transfer {
            // AVFoundation reads through the download instead of fetching again.
            asset = AVURLAsset(url: transfer.assetURL)
            asset.resourceLoader.setDelegate(transfer, queue: transfer.queue)
        } else {
            // An explicit empty list must not fall back to AVFoundation's default cookies.
            asset = AVURLAsset(url: source.url, options: [AVURLAssetHTTPCookiesKey: source.cookies])
        }
        transfer = source.transfer
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain
        observe(item)
        player.replaceCurrentItem(with: item)
        try await waitUntilReady(item)
        if startAt > 0 { await seek(to: startAt) }
    }

    func play(rate: Float) async throws {
        playRequest += 1
        let request = playRequest
        // Alongside Live, mix with WebKit's session and never deactivate on
        // stop, failed loads or end of queue.
        ownsAudioSession = !alongsideLive
        try await audioSession.activate(spoken: spoken, alongsideLive: alongsideLive)
        // A pause or stop while the session was activating wins.
        guard request == playRequest, player.currentItem != nil else { return }
        player.playImmediately(atRate: rate)
        listenLog.notice("Audio play rate=\(self.player.rate) status=\(self.player.timeControlStatus.rawValue) live=\(self.alongsideLive)")
    }

    func pause() {
        playRequest += 1
        player.pause()
    }

    /// Exact for files. A stream may land up to a second early, which lets
    /// AVFoundation start from data it can fetch at once instead of hunting
    /// for the exact frame (much quicker for long MP3 episodes).
    func seek(to seconds: TimeInterval) async {
        let item = player.currentItem
        let before = isRemote ? CMTime(seconds: 1, preferredTimescale: 600) : .zero
        await player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600),
                          toleranceBefore: before, toleranceAfter: .zero)
        guard player.currentItem === item else { return }
        onEvent?(.buffer)
    }

    func setRate(_ rate: Float) {
        if player.rate > 0 { player.rate = rate }
        player.defaultRate = rate
    }

    func stop() {
        // Invalidate before pause/replacement can generate more KVO callbacks.
        removeItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isRemote = false
        transfer = nil
        playRequest += 1
        if ownsAudioSession {
            ownsAudioSession = false
            audioSession.deactivate()
        }
    }

    private func waitUntilReady(_ item: AVPlayerItem) async throws {
        // Combine's timeout finishes without a value, which reads as "not ready".
        // Everything stays on the main actor; no child task has to own the item.
        let ready = item.publisher(for: \.status)
            .first { $0 != .unknown }
            .map(Optional.some)
            .timeout(.seconds(TimeInterval(Self.loadTimeout.components.seconds)), scheduler: DispatchQueue.main)
            .values
        var status: AVPlayerItem.Status?
        for await value in ready { status = value }
        try Task.checkCancellation()
        switch status {
        case .readyToPlay?:
            return
        case .failed?:
            throw ListenError.playbackFailed(item.error?.localizedDescription ?? "the media couldn't be opened")
        default:
            player.replaceCurrentItem(with: nil)
            throw ListenError.playbackFailed("it didn't start loading within \(Int(Self.loadTimeout.components.seconds)) seconds")
        }
    }

    private func observe(_ item: AVPlayerItem) {
        removeItemObservers()
        let callbacks = ListenBufferCallbackCoalescer { [weak self, weak item] in
            guard let self, let item, self.player.currentItem === item else { return }
            self.onEvent?(.buffer)
        }
        observations.bufferCallbacks = callbacks
        let center = NotificationCenter.default
        observations.itemObservers.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item,
                                                queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                self.onEvent?(.ended)
            }
        })
        observations.itemObservers.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item,
                                                queue: .main) { [weak self, weak item] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                self.onEvent?(.failed(error?.localizedDescription ?? "playback stopped unexpectedly"))
            }
        })
        observations.itemObservers.append(center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item,
                                                queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                self.onEvent?(.buffer)
            }
        })
        // Both KVO sources share one slot and capture only the thread-safe
        // helper. No actor task (or main-queue block) is created per KVO event.
        observations.itemKeyValueObservers = [
            item.observe(\.loadedTimeRanges) { _, _ in callbacks.request() },
            player.observe(\.timeControlStatus) { player, _ in
                listenLog.notice("Audio status=\(player.timeControlStatus.rawValue) waiting=\(player.reasonForWaitingToPlay?.rawValue ?? "none", privacy: .public)")
                callbacks.request()
            }
        ]
    }

    private func removeItemObservers() {
        observations.bufferCallbacks?.invalidate()
        observations.bufferCallbacks = nil
        observations.itemObservers.forEach(NotificationCenter.default.removeObserver)
        observations.itemObservers = []
        observations.itemKeyValueObservers = []
    }
}

// MARK: - Lock screen

/// What the lock screen, Control Center, AirPods, and CarPlay show and send.
@MainActor
protocol ListenNowPlaying: AnyObject {
    func connect(_ commands: ListenRemoteCommands)
    func show(_ item: ListenItem, position: TimeInterval, duration: TimeInterval?, rate: Float, playing: Bool)
    func clear()
}

struct ListenRemoteCommands: Sendable {
    var play: @MainActor @Sendable () -> Void
    var pause: @MainActor @Sendable () -> Void
    var toggle: @MainActor @Sendable () -> Void
    var skip: @MainActor @Sendable (_ seconds: TimeInterval) -> Void
    var seek: @MainActor @Sendable (_ position: TimeInterval) -> Void
    var next: @MainActor @Sendable () -> Void
    var previous: @MainActor @Sendable () -> Void
    var rate: @MainActor @Sendable (_ rate: Float) -> Void
}

@MainActor
final class SystemNowPlaying: ListenNowPlaying {
    nonisolated static let skipBack: TimeInterval = 15
    nonisolated static let skipForward: TimeInterval = 30

    private var artworkURL: URL?
    private var artworkSourceID: UUID?
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private let artworkStore: ListenArtworkStore

    init(artwork: ListenArtworkStore) {
        artworkStore = artwork
    }

    func connect(_ commands: ListenRemoteCommands) {
        let center = MPRemoteCommandCenter.shared()
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBack)]
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForward)]
        center.changePlaybackRateCommand.supportedPlaybackRates = ListenPlayer.rates.map { NSNumber(value: $0) }
        Self.installHandlers(center, commands: commands)
    }

    /// Form the MediaPlayer closures outside actor isolation: the framework
    /// may invoke them on any thread. Only Sendable values cross to MainActor.
    private nonisolated static func installHandlers(_ center: MPRemoteCommandCenter, commands: ListenRemoteCommands) {
        center.playCommand.addTarget { _ in deliver(commands.play); return .success }
        center.pauseCommand.addTarget { _ in deliver(commands.pause); return .success }
        center.togglePlayPauseCommand.addTarget { _ in deliver(commands.toggle); return .success }
        center.skipBackwardCommand.addTarget { _ in
            deliver { commands.skip(-skipBack) }; return .success
        }
        center.skipForwardCommand.addTarget { _ in
            deliver { commands.skip(skipForward) }; return .success
        }
        center.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            deliver { commands.seek(position) }
            return .success
        }
        center.nextTrackCommand.addTarget { _ in deliver(commands.next); return .success }
        center.previousTrackCommand.addTarget { _ in deliver(commands.previous); return .success }
        center.changePlaybackRateCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = event.playbackRate
            deliver { commands.rate(rate) }
            return .success
        }
    }

    nonisolated static func deliver(_ action: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { action() }
        } else {
            Task { @MainActor in action() }
        }
    }

    func show(_ item: ListenItem, position: TimeInterval, duration: TimeInterval?, rate: Float, playing: Bool) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artist = item.artist, !artist.isEmpty { info[MPMediaItemPropertyArtist] = artist }
        if let album = item.album, !album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = album }
        if let duration = duration ?? item.duration, duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if item.artworkURL == artworkURL, let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        loadArtwork(for: item)
    }

    /// MediaPlayer asks for the image on its own queue. A closure formed in
    /// this main-actor class would be main-actor isolated and trap there.
    nonisolated static func artwork(_ image: PlatformImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    func clear() {
        artworkTask?.cancel()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private func loadArtwork(for item: ListenItem) {
        guard item.artworkURL != artworkURL || item.sourceID != artworkSourceID else { return }
        artworkURL = item.artworkURL
        artworkSourceID = item.sourceID
        artwork = nil
        artworkTask?.cancel()
        guard let url = item.artworkURL else { return }
        let store = artworkStore
        artworkTask = Task { [weak self] in
            // From the saved file, which is lock-screen size.
            guard let image = await store.image(for: item, pixels: ListenArtworkStore.savedPixels),
                  !Task.isCancelled, let self, self.artworkURL == url else { return }
            let artwork = Self.artwork(image)
            self.artwork = artwork
            var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            guard info[MPMediaItemPropertyTitle] != nil else { return }
            info[MPMediaItemPropertyArtwork] = artwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }
}
