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
        let library = SoundPackLibrary.shared
        return (library.receivePCM, Float(library.volume))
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
            for player in players.values { player.volume = Float(volume) }
            // Coalesce slider changes before resampling the tail on each connection.
            volumeTask?.cancel()
            volumeTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.notifyToneChanged()
            }
        }
    }

    private var volumeTask: Task<Void, Never>?
    private var players: [SoundEvent: AVAudioPlayer] = [:]
    private var lastPlay: [SoundEvent: TimeInterval] = [:]
    private var preview: AVAudioPlayer?
    private var muteObservation: AnyCancellable?
    private(set) lazy var receivePCM = loadReceivePCM()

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
        volume = min(1, max(0, defaults.object(forKey: Self.volumeKey) as? Double ?? 1))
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
        receivePCM = loadReceivePCM()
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
                guard let player = players[event] else { continue }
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
        for player in players.values where player.isPlaying { player.stop() }
    }

    private func loadReceivePCM() -> Data {
        guard let url = selected.url(for: .receiveEnd),
              let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false),
              file.processingFormat.sampleRate == 24_000, file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= 240_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let pcm = buffer.int16ChannelData?[0] else { return Data() }
        return Data(bytes: pcm, count: Int(buffer.frameLength) * 2)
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
                if let last = lastPlay[event], now - last < 0.6 || players[event]?.isPlaying == true { return false }
                lastPlay[event] = now
            }
        }
        if players[event] == nil, let url = selected.url(for: event) {
            players[event] = try? AVAudioPlayer(contentsOf: url)
        }
        guard let player = players[event] else { return false }
        #if os(macOS)
        if player.currentDevice != outputDeviceUID { player.currentDevice = outputDeviceUID }
        #endif
        if previewing { preview = player }
        else if preview === player { preview = nil }
        player.volume = Float(volume)
        player.currentTime = 0
        return player.play()
    }
}
