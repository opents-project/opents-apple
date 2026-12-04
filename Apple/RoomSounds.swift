import AVFoundation

enum RoomSound: String, CaseIterable {
    case connected, disconnected, roomChanged, memberJoined, memberLeft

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
    private var players: [RoomSound: AVAudioPlayer] = [:]

    func play(_ cue: RoomSound, outputDeviceUID: String? = nil) {
        guard cue.isEnabled() else { return }
        if players[cue] == nil, let url = Bundle.main.url(forResource: cue.rawValue, withExtension: "wav") {
            players[cue] = try? AVAudioPlayer(contentsOf: url)
        }
        guard let player = players[cue] else { return }
        #if os(macOS)
        if player.currentDevice != outputDeviceUID { player.currentDevice = outputDeviceUID }
        #endif
        player.currentTime = 0
        player.play()
    }
}
