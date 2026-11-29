#if os(macOS)
import AVFAudio
import Foundation

@main
enum MacVoicePlaybackVolumeCheck {
    @MainActor
    static func main() throws {
        if CommandLine.arguments.count == 2 {
            let store = UserDefaults(suiteName: CommandLine.arguments[1])!
            precondition(MacVoicePlaybackVolume(store: store).gain == 0.25)
            return
        }

        let suite = "org.opents-project.tests.playbackVolume.\(UUID())"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let volume = MacVoicePlaybackVolume(store: store)
        precondition(volume.gain == 1)

        let firstRoute = try OfflinePlayback()
        let firstObservation = volume.bind(to: firstRoute.engine.mainMixerNode)
        let normal = try firstRoute.measure()
        precondition(normal > 0.1, "Default PCM peak: \(normal)")
        volume.setGain(0.25)
        let quieter = try firstRoute.measure()
        precondition(abs(quieter / normal - 0.25) < 0.01)

        firstRoute.player.volume = 0
        volume.setGain(0.6)
        let muted = try firstRoute.measure()
        precondition(muted < 0.001)
        firstRoute.player.volume = 1
        let unmuted = try firstRoute.measure()
        precondition(abs(unmuted / normal - 0.6) < 0.01)

        firstObservation.cancel()
        volume.setGain(-1)
        precondition(volume.gain == 0)
        let nextRoute = try OfflinePlayback()
        let nextObservation = volume.bind(to: nextRoute.engine.mainMixerNode)
        defer { nextObservation.cancel() }
        let silent = try nextRoute.measure()
        precondition(silent < 0.001, "Zero-gain PCM peak: \(silent), mixer gain: \(nextRoute.engine.mainMixerNode.outputVolume)")
        precondition(abs(firstRoute.engine.mainMixerNode.outputVolume - 0.6) < 0.001)
        volume.setGain(2)
        precondition(volume.gain == 1)
        let restored = try nextRoute.measure()
        precondition(abs(restored / normal - 1) < 0.01)
        volume.setGain(.nan)
        precondition(volume.gain == 1)

        volume.setGain(0.25)
        precondition(store.synchronize())
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [suite]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0)
        print("PASS: live offline PCM gain, mute independence, replacement mixer, and restart persistence")
    }
}

private final class OfflinePlayback {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let frames: AVAudioFrameCount = 960

    init() throws {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: frames)
        try engine.start()
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        input.frameLength = frames
        for channel in 0..<2 {
            for index in 0..<Int(frames) {
                input.floatChannelData![channel][index] = 0.5 * sin(Float(index) * .pi / 24)
            }
        }
        player.scheduleBuffer(input, at: nil, options: .loops)
        player.play()
    }

    deinit {
        player.stop()
        engine.stop()
    }

    func measure() throws -> Float {
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        for _ in 0..<6 {
            let status = try engine.renderOffline(frames, to: output)
            precondition(status == .success && output.frameLength == frames)
        }
        let samples = UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(frames))
        return samples.lazy.map { abs($0) }.max()!
    }
}
#endif
