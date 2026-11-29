#if os(macOS)
import AppKit
import AudioToolbox
import CoreAudio
import SwiftUI

// Mac-only Music controls: the Now Playing popover, seeking, volume and the
// output picker. MusicKit's player has no volume or route of its own on the
// Mac, so these drive the system output, like the menu bar's Sound menu.

// MARK: - Playhead

/// The only place that polls the playhead. The timer stops while paused, and
/// a seek redraws a paused playhead through `seekRevision`.
struct MusicPlayheadReader<Content: View>: View {
    let player: MusicPlayer
    @ViewBuilder var content: (TimeInterval) -> Content

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !player.isPlaying)) { _ in
            let _ = player.seekRevision
            content(player.playbackTime)
        }
    }
}

/// A seek track for the bar: a hairline that thickens and scrubs on hover, or
/// an inline slider in the wide bar.
struct MusicSeekTrack: View {
    let time: TimeInterval
    let duration: TimeInterval
    var hairline = false
    @Binding var scrubbing: TimeInterval?
    var onSeek: (TimeInterval) -> Void

    @State private var hover: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let shown = scrubbing ?? min(time, duration)
            let active = hover != nil || scrubbing != nil
            let height: CGFloat = hairline ? (active ? 4 : 2) : 4
            let x = width * fraction(shown)
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.12))
                Capsule().fill(.primary.opacity(hairline ? 0.85 : 0.7)).frame(width: max(height, x))
            }
            .frame(height: height)
            .overlay(alignment: .leading) {
                if !hairline && active {
                    Circle().fill(.white)
                        .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
                        .frame(width: 12, height: 12)
                        .offset(x: min(max(0, x - 6), width - 12))
                }
            }
            .frame(maxHeight: .infinity, alignment: hairline ? .bottom : .center)
            .padding(.bottom, hairline ? (active ? 3 : 4) : 0)
            .overlay(alignment: .topLeading) {
                if hairline, let hover {
                    let value = scrubbing ?? Double(hover) * duration
                    Text(ListenFormat.time(value))
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.background)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.primary, in: Capsule())
                        .fixedSize()
                        .offset(x: min(max(0, width * hover - 20), width - 40), y: -16)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hover = min(1, max(0, point.x / width))
                case .ended: hover = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let f = min(1, max(0, value.location.x / width))
                        hover = f
                        scrubbing = Double(f) * duration
                    }
                    .onEnded { _ in
                        if let target = scrubbing { onSeek(target) }
                        scrubbing = nil
                    }
            )
            .animation(.snappy(duration: 0.12), value: active)
        }
        .accessibilityElement()
        .accessibilityLabel("Song position")
        .accessibilityValue("\(ListenFormat.time(time)) of \(ListenFormat.time(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onSeek(time + 10)
            case .decrement: onSeek(time - 10)
            @unknown default: break
            }
        }
    }

    private func fraction(_ value: TimeInterval) -> CGFloat {
        duration > 0 ? CGFloat(min(1, max(0, value / duration))) : 0
    }
}

/// The compact bar's bottom edge: progress at a glance, a scrubber on hover.
struct MusicBarProgress: View {
    let player: MusicPlayer
    @State private var scrubbing: TimeInterval?

    var body: some View {
        if let duration = player.duration, duration > 0 {
            MusicPlayheadReader(player: player) { time in
                MusicSeekTrack(time: time, duration: duration, hairline: true,
                               scrubbing: $scrubbing) { player.seek(to: $0) }
            }
            .frame(height: 12)
        }
    }
}

/// The wide bar's always-visible scrubber, with elapsed and remaining time.
struct MusicInlineScrubber: View {
    let player: MusicPlayer
    @State private var scrubbing: TimeInterval?

    var body: some View {
        let duration = player.duration ?? 0
        MusicPlayheadReader(player: player) { time in
            let shown = scrubbing ?? min(time, duration)
            HStack(spacing: 10) {
                Text(ListenFormat.time(shown))
                    .frame(minWidth: 34, alignment: .trailing)
                MusicSeekTrack(time: time, duration: duration,
                               scrubbing: $scrubbing) { player.seek(to: $0) }
                    .frame(height: 18)
                Text("-" + ListenFormat.time(max(0, duration - shown)))
                    .frame(minWidth: 38, alignment: .leading)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .opacity(duration > 0 ? 1 : 0.4)
        .disabled(duration <= 0)
    }
}

// MARK: - Output

/// The Mac's default output: its volume, as in the menu bar's Sound slider,
/// and the outputs it can switch to. MusicKit plays through this output, so
/// switching here moves Music (and every other app), like Control Center.
/// Listens to Core Audio only while a control is on screen.
@MainActor
@Observable
final class SystemAudioOutput {
    struct Device: Identifiable, Equatable {
        let id: AudioObjectID
        let name: String
        let transport: UInt32

        var isAirPlay: Bool { transport == kAudioDeviceTransportTypeAirPlay }

        var symbol: String {
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
            case kAudioDeviceTransportTypeAirPlay: return "hifispeaker.fill"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "headphones"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "tv"
            default: return "speaker.wave.2.fill"
            }
        }
    }

    /// nil when the current output has no adjustable volume.
    private(set) var level: Float?
    private(set) var muted = false
    private(set) var devices: [Device] = []
    private(set) var currentID: AudioObjectID?

    var current: Device? { devices.first { $0.id == currentID } }

    @ObservationIgnored private var device = AudioObjectID(kAudioObjectUnknown)
    @ObservationIgnored private var users = 0
    @ObservationIgnored private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    @ObservationIgnored private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let defaultOutput = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static let deviceList = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static let volume = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    private static let mute = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    /// System Settings → Sound → Output, which lists every AirPlay speaker.
    static let soundSettings = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?output")!

    func start() {
        users += 1
        guard users == 1 else { return }
        for property in [Self.defaultOutput, Self.deviceList] {
            var address = property
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.attachToDefaultDevice() }
            }
            if AudioObjectAddPropertyListenerBlock(Self.system, &address, .main, block) == noErr {
                systemListeners.append((property, block))
            }
        }
        attachToDefaultDevice()
    }

    func stop() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        for (property, block) in systemListeners {
            var address = property
            AudioObjectRemovePropertyListenerBlock(Self.system, &address, .main, block)
        }
        systemListeners = []
        detachDevice()
    }

    func set(_ value: Float) {
        guard device != kAudioObjectUnknown else { return }
        var level = Float32(min(1, max(0, value)))
        var address = Self.volume
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &level)
        if muted && level > 0 {
            var off: UInt32 = 0
            var muteAddress = Self.mute
            if AudioObjectHasProperty(device, &muteAddress) {
                AudioObjectSetPropertyData(device, &muteAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
            }
        }
        refreshVolume()
    }

    /// Makes `id` the Mac's output. The listener picks up the change.
    func select(_ id: AudioObjectID) {
        guard id != currentID else { return }
        var target = id
        var address = Self.defaultOutput
        let status = AudioObjectSetPropertyData(Self.system, &address, 0, nil,
                                                UInt32(MemoryLayout<AudioObjectID>.size), &target)
        if status != noErr { musicLog.error("output.select failed status=\(status)") }
    }

    private func attachToDefaultDevice() {
        detachDevice()
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = Self.defaultOutput
        if AudioObjectGetPropertyData(Self.system, &address, 0, nil, &size, &id) == noErr {
            device = id
        }
        if device != kAudioObjectUnknown {
            for property in [Self.volume, Self.mute] {
                var address = property
                guard AudioObjectHasProperty(device, &address) else { continue }
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.refreshVolume() }
                }
                if AudioObjectAddPropertyListenerBlock(device, &address, .main, block) == noErr {
                    deviceListeners.append((property, block))
                }
            }
        }
        let newID: AudioObjectID? = device == kAudioObjectUnknown ? nil : device
        if currentID != newID { currentID = newID }
        let list = Self.outputDevices()
        if devices != list { devices = list }
        refreshVolume()
    }

    private func detachDevice() {
        for (property, block) in deviceListeners {
            var address = property
            AudioObjectRemovePropertyListenerBlock(device, &address, .main, block)
        }
        deviceListeners = []
        device = AudioObjectID(kAudioObjectUnknown)
    }

    private func refreshVolume() {
        var address = Self.volume
        var settable: DarwinBoolean = false
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        let readable = device != kAudioObjectUnknown
            && AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
            && AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr
        let newLevel: Float? = readable ? value : nil
        if level != newLevel { level = newLevel }

        var muteAddress = Self.mute
        var muteValue: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        let isMuted = device != kAudioObjectUnknown && AudioObjectHasProperty(device, &muteAddress)
            && AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &muteValue) == noErr && muteValue != 0
        if muted != isMuted { muted = isMuted }
    }

    // MARK: Core Audio reads

    /// Outputs the Mac would offer as its default (skips aggregate helpers,
    /// meeting-app drivers and input-only devices).
    private static func outputDevices() -> [Device] {
        var address = deviceList
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasOutputStreams(id),
                  uint32(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyScopeOutput) == 1,
                  uint32(id, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) != 1
            else { return nil }
            let transport = uint32(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) ?? 0
            let name = (transport == kAudioDeviceTransportTypeAirPlay ? dataSourceName(id) : nil) ?? string(id, kAudioObjectPropertyName)
            return name.map { Device(id: id, name: $0, transport: transport) }
        }
    }

    private static func hasOutputStreams(_ id: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        let name = value?.takeRetainedValue() as String?
        return name?.isEmpty == false ? name : nil
    }

    /// Core Audio calls every AirPlay output "AirPlay"; its data source is the
    /// speaker's own name (e.g. "Living Room") when the driver provides one.
    private static func dataSourceName(_ id: AudioObjectID) -> String? {
        guard var source = uint32(id, kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput) else { return nil }
        var name: Unmanaged<CFString>?
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        return withUnsafeMutablePointer(to: &source) { input in
            withUnsafeMutablePointer(to: &name) { output in
                var translation = AudioValueTranslation(mInputData: input, mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                                                        mOutputData: output, mOutputDataSize: size)
                var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSourceNameForIDCFString,
                                                         mScope: kAudioDevicePropertyScopeOutput,
                                                         mElement: kAudioObjectPropertyElementMain)
                var translationSize = UInt32(MemoryLayout<AudioValueTranslation>.size)
                guard AudioObjectGetPropertyData(id, &address, 0, nil, &translationSize, &translation) == noErr,
                      let value = output.pointee?.takeRetainedValue() as String?, !value.isEmpty else { return nil }
                return value
            }
        }
    }
}

/// System output volume, or a disabled slider when the output has none.
struct MusicVolumeSlider: View {
    var showsLoudIcon = true
    @State private var output = SystemAudioOutput()

    var body: some View {
        let level = output.muted ? 0 : (output.level ?? 0)
        HStack(spacing: 8) {
            Image(systemName: level == 0 ? "speaker.slash.fill" : "speaker.fill")
                .frame(width: 16)
            Slider(value: Binding(get: { Double(level) }, set: { output.set(Float($0)) }), in: 0...1)
                .controlSize(.small)
                .disabled(output.level == nil)
                .accessibilityLabel("Volume")
                .accessibilityValue(output.level == nil ? "Not adjustable" : "\(Int((level * 100).rounded())) percent")
            if showsLoudIcon {
                Image(systemName: "speaker.wave.3.fill")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(output.level == nil ? "This output's volume can't be changed here" : "Mac output volume")
        .onAppear { output.start() }
        .onDisappear { output.stop() }
    }
}

/// Pick one output for the Mac. AirPlay speakers that aren't playing yet are
/// invisible to public APIs, so they're picked in Sound settings.
struct MusicOutputMenu: View {
    /// Shows the current output's name next to the icon (Now Playing popover).
    var showsName = false
    @State private var output = SystemAudioOutput()
    @Environment(\.openURL) private var openURL

    var body: some View {
        Menu {
            Picker("Output", selection: Binding(
                get: { output.currentID ?? AudioObjectID(kAudioObjectUnknown) },
                set: { output.select($0) })) {
                ForEach(output.devices) { device in
                    Label(device.name, systemImage: device.symbol).tag(device.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button {
                openURL(SystemAudioOutput.soundSettings)
            } label: {
                Label("AirPlay Speakers…", systemImage: "airplayaudio")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "airplayaudio")
                    .foregroundStyle(output.current?.isAirPlay == true ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                if showsName, let name = output.current?.name {
                    Text(name)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Output: \(output.current?.name ?? "Unknown")")
        .accessibilityLabel("Audio output")
        .accessibilityValue(output.current?.name ?? "Unknown")
        .onAppear { output.start() }
        .onDisappear { output.stop() }
    }
}

// MARK: - Now Playing popover

/// Opened by clicking the song in the Music bar. Closing it never stops music.
struct MusicNowPlayingView: View {
    let player: MusicPlayer
    var onShowInMusic: () -> Void

    var body: some View {
        if let track = player.nowPlaying {
            VStack(spacing: 14) {
                ArtworkView(url: player.largeArtworkURL ?? track.artworkURL, size: 284)
                    .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.headline)
                            .lineLimit(2)
                        Text(track.subtitle.isEmpty ? "Apple Music" : track.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    moreMenu(track)
                }
                MusicPlayheadReader(player: player) { time in
                    ListenScrubber(position: time, duration: player.duration, buffered: nil) { player.seek(to: $0) }
                }
                transport
                MusicVolumeSlider()
                Divider()
                HStack {
                    MusicOutputMenu(showsName: true)
                    Spacer()
                    Button(action: onShowInMusic) {
                        Image(systemName: "list.bullet")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show in Music")
                    .accessibilityLabel("Show in Music")
                    .accessibilityIdentifier("musicNowPlayingShowInMusic")
                }
            }
            .padding(18)
            .frame(width: 320)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("musicNowPlaying")
        }
    }

    private var transport: some View {
        HStack {
            Button { player.setShuffle(!player.shuffle) } label: {
                Image(systemName: "shuffle")
                    .foregroundStyle(player.shuffle ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Shuffle")
            .accessibilityValue(player.shuffle ? "On" : "Off")
            Spacer()
            Button { Task { try? await player.previous() } } label: {
                Image(systemName: "backward.fill").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Previous Song")
            Spacer()
            Button { Task { await player.togglePlayPause() } } label: {
                Group {
                    if player.status == .loading {
                        ProgressView().controlSize(.regular)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(player.isPlaying ? "Pause Music" : "Play Music")
            .accessibilityIdentifier("musicNowPlayingPlayPause")
            Spacer()
            Button { Task { try? await player.next() } } label: {
                Image(systemName: "forward.fill").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Next Song")
            Spacer()
            // Balances shuffle so play/pause stays centred.
            Color.clear.frame(width: 36, height: 36).accessibilityHidden(true)
        }
        .font(.title2)
        .buttonStyle(.plain)
    }

    private func moreMenu(_ track: MusicTrack) -> some View {
        Menu {
            if let url = player.shareURL {
                ShareLink(item: url, subject: Text(track.title)) {
                    Label("Share Song", systemImage: "square.and.arrow.up")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                } label: {
                    Label("Copy Apple Music Link", systemImage: "link")
                }
                Divider()
            }
            Button(action: onShowInMusic) {
                Label("Show in Music", systemImage: "music.note.list")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .accessibilityIdentifier("musicNowPlayingMore")
    }
}
#endif
