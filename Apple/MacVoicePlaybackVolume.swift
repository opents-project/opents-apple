#if os(macOS)
import AVFAudio
import Combine
import Foundation

@MainActor
final class MacVoicePlaybackVolume: ObservableObject {
    static let shared = MacVoicePlaybackVolume()

    @Published private(set) var gain: Double

    private static let storageKey = "voicePlaybackVolume.v1"
    private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        gain = Self.normalized(store.object(forKey: Self.storageKey) as? Double ?? 1)
    }

    func setGain(_ gain: Double) {
        let gain = Self.normalized(gain)
        guard gain != self.gain else { return }
        self.gain = gain
        store.set(gain, forKey: Self.storageKey)
    }

    func bind(to mixer: AVAudioMixerNode) -> AnyCancellable {
        $gain.sink { [weak mixer] gain in
            mixer?.outputVolume = Float(gain)
        }
    }

    private static func normalized(_ gain: Double) -> Double {
        guard gain.isFinite else { return 1 }
        return min(max(gain, 0), 1)
    }
}
#endif
