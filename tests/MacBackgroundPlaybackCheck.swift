import AVFoundation
import Foundation

@main
enum MacBackgroundPlaybackCheck {
    @MainActor static func main() throws {
        let suite = "OpenTS.MacBackgroundPlayback.\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let mute = AppAudioMute(preferences: preferences)
        let audio = VoiceAudio(appMute: mute)
        audio.setTabSelected(false)
        let background = ReceiveProbe(noHandle: .init())
        audio.connect(background, serverKey: suite)
        precondition(!audio.allowsRoomSounds)
        audio.setSharedPlaybackAvailable(true)
        precondition(background.receiving && !background.hasInput && !background.micMuted)
        precondition(!audio.output && audio.allowsRoomSounds)
        audio.press(true)
        audio.setShortcutHeld(true)
        audio.setContinuousTransmission(true)
        precondition(!audio.roomTalking && !audio.canStartTalkGroup && !audio.continuousArmed)

        let mixer = MacPlaybackMix()
        let incoming = audio.playbackSource!
        let foreground = ReceiveProbe(noHandle: .init())
        let muted: MacPlaybackMix.Source = { Data() }
        let current: MacPlaybackMix.Source = { foreground.playbackPcm() }
        mixer.replace([muted, incoming])
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let slot = PlaybackSlot(format: format)!
        func check(_ left: Float, _ right: Float) {
            slot.fill(mixer.next())
            let data = slot.buffer.floatChannelData!
            precondition(data[0][0] == left && data[1][959] == right)
        }
        check(0.75, -0.5)
        mixer.replace([current, incoming])
        check(1, -1)
        precondition(background.pulls == 2 && foreground.pulls == 1)
        let negative = [Float](repeating: -0.75, count: 1920).withUnsafeBytes { Data($0) }
        mixer.replace([current, incoming, { negative }])
        check(0.75, -1) // Clamp after summing, not after each source.
        mute.setMicrophoneMuted(true)
        precondition(background.receiving && background.micMuted && audio.allowsRoomSounds)
        mute.setOutputMuted(true)
        precondition(!background.receiving && !audio.allowsRoomSounds)
        mute.setOutputMuted(false)
        mute.setMicrophoneMuted(false)
        precondition(background.receiving && !background.hasInput && !background.micMuted)
        audio.setSharedPlaybackAvailable(false)
        precondition(!background.receiving && !audio.allowsRoomSounds)
        audio.setSharedPlaybackAvailable(true)
        precondition(background.receiving && audio.allowsRoomSounds)
        audio.disconnect()
        precondition(!background.receiving && !audio.allowsRoomSounds && audio.playbackSource == nil)
        mixer.replace([muted])
        check(0, 0)
        precondition(background.pulls == 3)
        print("PASS: background stereo, clipping, input isolation, room sounds, global mute and removal")
    }
}

// Single-threaded test double. No permission requests or hardware are needed.
private final class ReceiveProbe: Voice, @unchecked Sendable {
    var receiving = false
    var hasInput = false
    var micMuted = false
    var pulls = 0
    override func setIntercomReceiveTone(pcm24k: Data, volume: Float) {}
    override func setIntercomReceiveToneEnabled(enabled: Bool) {}
    override func setDevices(microphone: Bool, output: Bool, micMuted: Bool, outputMuted: Bool) {
        receiving = output && !outputMuted
        hasInput = microphone
        self.micMuted = micMuted
    }
    override func playbackPcm() -> Data {
        pulls += 1
        let samples: [Float] = (0..<1920).map { $0.isMultiple(of: 2) ? 0.75 : -0.5 }
        return samples.withUnsafeBytes { Data($0) }
    }
}
