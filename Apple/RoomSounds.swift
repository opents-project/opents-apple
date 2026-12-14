import AVFoundation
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
        UserDefaults.standard.object(forKey: soundPreference) as? Bool ?? true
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
    private var players: [String: AVAudioPlayer] = [:]

    func play(_ cue: RoomSound, outputDeviceUID: String? = nil) {
        guard cue.isEnabled() else { return }
        playResource(cue.rawValue, outputDeviceUID: outputDeviceUID)
    }

    func playIntercom(_ cue: IntercomCue, audible: Bool, outputDeviceUID: String? = nil) {
        cue.playHaptic()
        guard audible, IntercomCue.soundEnabled else { return }
        playResource(cue.rawValue, outputDeviceUID: outputDeviceUID)
    }

    private func playResource(_ name: String, outputDeviceUID: String?) {
        if players[name] == nil, let url = Bundle.main.url(forResource: name, withExtension: "wav") {
            players[name] = try? AVAudioPlayer(contentsOf: url)
        }
        guard let player = players[name] else { return }
        #if os(macOS)
        if player.currentDevice != outputDeviceUID { player.currentDevice = outputDeviceUID }
        #endif
        player.currentTime = 0
        player.play()
    }
}
