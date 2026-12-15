import AVFoundation
import Combine
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum IntercomCue: String {
    case start = "intercom_start"
    case end = "intercom_end"

    static let soundPreference = "intercom.feedback.sound"

    static var soundEnabled: Bool {
        SoundEvent.receiveEnd.isEnabled()
    }

    @MainActor func playHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: self == .start ? .light : .soft).impactOccurred()
        #else
        NSHapticFeedbackManager.defaultPerformer.perform(self == .start ? .alignment : .levelChange, performanceTime: .now)
        #endif
    }
}

enum RoomSound: String, CaseIterable {
    case connected, disconnected, roomChanged, memberJoined, memberLeft, poke

    var preferenceKey: String { "roomSound.v1." + rawValue }

    func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: preferenceKey) as? Bool ?? true
    }

    static func changes(from previous: Snapshot?, to current: Snapshot) -> [Self] {
        guard !current.server.isEmpty else { return [] }
        guard let previous, !previous.server.isEmpty else { return [.connected] }
        guard current.currentRoom != nil else { return [] }
        if previous.currentRoom != current.currentRoom { return [.roomChanged] }
        let before = Set(previous.peerIds)
        let after = Set(current.peerIds)
        var sounds: [Self] = []
        if !before.isSubset(of: after) { sounds.append(.memberLeft) }
        if !after.isSubset(of: before) { sounds.append(.memberJoined) }
        return sounds
    }
}

@MainActor
final class RoomSounds {
    static let receiveToneChanged = Notification.Name("OpenTS.receiveToneChanged")

    func play(_ cue: RoomSound, outputDeviceUID: String? = nil) {
        let event: SoundEvent = switch cue {
        case .connected: .connected
        case .disconnected: .disconnected
        case .roomChanged: .roomChanged
        case .memberJoined: .memberJoined
        case .memberLeft: .memberLeft
        case .poke: .poke
        }
        SoundPackLibrary.shared.play(event, outputDeviceUID: outputDeviceUID)
    }

    func playEvent(_ key: String, outputDeviceUID: String? = nil) {
        guard let event = SoundEvent(rawValue: key) else { return }
        SoundPackLibrary.shared.play(event, outputDeviceUID: outputDeviceUID)
    }

    func playIntercom(_ cue: IntercomCue, audible: Bool, outputDeviceUID: String? = nil) {
        cue.playHaptic()
        guard audible else { return }
        SoundPackLibrary.shared.play(cue == .start ? .intercomStart : .intercomEnd, outputDeviceUID: outputDeviceUID)
    }

    func receiveTone() -> (pcm: Data, volume: Float) {
        SoundPackLibrary.shared.receiveTone()
    }
}

// Both AVAudioPlayer and the intercom mixer cap their volume at unity. Prepare
// one peak-safe amplified clip and use the remaining attenuation for the slider.
struct SoundClip {
    static let volumeRange = 0.0...2.0
    let pcm: Data
    let rate: UInt32
    let gain: Double

    init?(url: URL, boost: Bool) {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false),
              [24_000, 48_000].contains(file.processingFormat.sampleRate), file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= Int64(file.processingFormat.sampleRate) * 10,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let samples = buffer.int16ChannelData?[0]
        else { return nil }
        rate = UInt32(file.processingFormat.sampleRate)
        let frames = UnsafeMutableBufferPointer(start: samples, count: Int(buffer.frameLength))
        gain = boost ? Self.amplify(frames) : 1
        pcm = Data(bytes: samples, count: frames.count * 2)
        withExtendedLifetime(buffer) {}
    }

    static func amplify(_ samples: UnsafeMutableBufferPointer<Int16>) -> Double {
        let peak = samples.reduce(0) { max($0, abs(Int($1))) }
        guard peak > 0, peak < Int16.max else { return 1 }
        let gain = min(volumeRange.upperBound, Double(Int16.max) / Double(peak))
        for i in samples.indices {
            samples[i] = Int16((Double(samples[i]) * gain).rounded())
        }
        return gain
    }

    func wave() -> Data {
        var data = VoiceWave.header(sampleCount: UInt32(pcm.count / 2), channels: 1, sampleRate: rate)
        data.append(pcm)
        return data
    }

    static func attenuation(_ volume: Double, gain: Double) -> Float {
        Float(min(1, max(0, volume / gain)))
    }
}

@MainActor
private struct SoundPlayer {
    let player: AVAudioPlayer
    let boosted: Bool
    let gain: Double

    init(url: URL, boosted: Bool) throws {
        self.boosted = boosted
        if boosted, let clip = SoundClip(url: url, boost: true) {
            gain = clip.gain
            player = try AVAudioPlayer(data: clip.wave(), fileTypeHint: AVFileType.wav.rawValue)
        } else {
            gain = 1
            player = try AVAudioPlayer(contentsOf: url)
        }
    }

    func setVolume(_ volume: Double) {
        player.volume = SoundClip.attenuation(volume, gain: gain)
    }
}

@MainActor
final class SoundPackLibrary: ObservableObject {
    static let shared = SoundPackLibrary()
    static let root = URL.applicationSupportDirectory.appending(path: "OpenTS/SoundPacks-v1", directoryHint: .isDirectory)
    private let defaults: UserDefaults
    private static let selectionKey = "soundPack.v1"
    private static let volumeKey = "soundVolume.v1"
    @Published private(set) var packs: [SoundPack]
    @Published private(set) var selected: SoundPack
    @Published var volume: Double {
        didSet {
            defaults.set(volume, forKey: Self.volumeKey)
            for player in players.values { player.setVolume(volume) }
            // Coalesce slider changes before resampling the tail on each connection.
            volumeTask?.cancel()
            volumeTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.notifyToneChanged()
            }
        }
    }

    private var volumeTask: Task<Void, Never>?
    private var players: [SoundEvent: SoundPlayer] = [:]
    private var lastPlay: [SoundEvent: TimeInterval] = [:]
    private var preview: AVAudioPlayer?
    private var muteObservation: AnyCancellable?
    private var receiveClip: SoundClip?
    private var receiveBoosted = false

    init(defaults: UserDefaults = .standard, root: URL? = nil) {
        self.defaults = defaults
        // Snapshot old choices once. Subsequent toggles stay independent.
        for event in [SoundEvent.lost, .reconnected, .moved, .kicked, .intercomStart, .intercomEnd, .receiveEnd]
            where defaults.object(forKey: event.preferenceKey) == nil {
            defaults.set(event.enabledByDefault(in: defaults), forKey: event.preferenceKey)
        }
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root ?? Self.root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )) ?? []
        let imported = folders.filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .compactMap { try? SoundPack(directory: $0) }
            .sorted { $0.id < $1.id }
        let options = SoundPack.builtIns + imported
        packs = options
        let id = defaults.string(forKey: Self.selectionKey)
        selected = options.first { $0.id == id } ?? .standard
        let saved = defaults.object(forKey: Self.volumeKey) as? Double ?? 1
        volume = min(SoundClip.volumeRange.upperBound, max(0, saved))
        muteObservation = AppAudioMute.shared.changes.sink { [weak self] state in
            if !state.allowsOutput { self?.stopAll() }
        }
    }

    func displayName(for pack: SoundPack) -> String {
        guard pack.directory != nil, packs.contains(where: { $0.id != pack.id && $0.name == pack.name }) else {
            return pack.name
        }
        return "\(pack.name) · \(pack.id.prefix(6))"
    }

    func select(_ id: String) {
        guard id != selected.id, let pack = packs.first(where: { $0.id == id }) else { return }
        stopAll()
        players.removeAll()
        lastPlay.removeAll()
        selected = pack
        defaults.set(id, forKey: Self.selectionKey)
        receiveClip = nil
        notifyToneChanged()
    }

    func add(_ pack: SoundPack) {
        packs.append(pack)
        select(pack.id)
    }

    func removeSelected() throws {
        guard let directory = selected.directory else { return }
        let id = selected.id
        try FileManager.default.removeItem(at: directory)
        select(SoundPack.standard.id)
        packs.removeAll { $0.id == id }
    }

    func isEnabled(_ group: SoundEventGroup) -> Bool {
        group.isEnabled(in: defaults)
    }

    func setEnabled(_ enabled: Bool, for group: SoundEventGroup) {
        guard enabled != isEnabled(group) else { return }
        objectWillChange.send()
        defaults.set(enabled, forKey: group.preferenceKey)
        if !enabled {
            for event in group.events {
                lastPlay.removeValue(forKey: event)
                guard let player = players[event]?.player else { continue }
                player.stop()
                if preview === player { preview = nil }
            }
        }
        if group == .intercom { notifyToneChanged() }
    }

    func notifyToneChanged() {
        NotificationCenter.default.post(name: RoomSounds.receiveToneChanged, object: nil)
    }

    func stopPreview() {
        preview?.stop()
        preview = nil
    }

    private func stopAll() {
        stopPreview()
        for cached in players.values where cached.player.isPlaying { cached.player.stop() }
    }

    func receiveTone() -> (pcm: Data, volume: Float) {
        let boost = volume > 1
        if receiveClip == nil || receiveBoosted != boost {
            receiveBoosted = boost
            receiveClip = selected.url(for: .receiveEnd).flatMap { SoundClip(url: $0, boost: boost) }
        }
        guard let clip = receiveClip, clip.rate == 24_000 else { return (Data(), min(1, Float(volume))) }
        return (clip.pcm, SoundClip.attenuation(volume, gain: clip.gain))
    }

    @discardableResult
    func play(_ event: SoundEvent, outputDeviceUID: String?, previewing: Bool = false) -> Bool {
        if previewing {
            guard volume > 0, isEnabled(event.group) else { return false }
            stopPreview()
        } else {
            guard volume > 0, event.isEnabled(in: defaults), AppAudioMute.shared.state.allowsOutput || event == .speakerMuted else {
                return false
            }
            // Bursts across servers should not restart the same spoken phrase at every event.
            if [.memberJoined, .memberLeft, .roomMessage, .serverMessage, .privateMessage, .permissionDenied, .poke].contains(event) {
                let now = ProcessInfo.processInfo.systemUptime
                if let last = lastPlay[event], now - last < 0.6 || players[event]?.player.isPlaying == true { return false }
                lastPlay[event] = now
            }
        }
        let boost = volume > 1
        if players[event]?.boosted != boost, let url = selected.url(for: event) {
            players[event]?.player.stop()
            players[event] = try? SoundPlayer(url: url, boosted: boost)
        }
        guard let cached = players[event] else { return false }
        let player = cached.player
        #if os(macOS)
        if player.currentDevice != outputDeviceUID { player.currentDevice = outputDeviceUID }
        #endif
        if previewing { preview = player }
        else if preview === player { preview = nil }
        cached.setVolume(volume)
        player.currentTime = 0
        return player.play()
    }
}
