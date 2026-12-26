import Combine
import Foundation

struct AppAudioMuteState: Equatable {
    var microphone = false
    var output = false

    var allowsMicrophone: Bool { !microphone }
    var allowsOutput: Bool { !output }
    var pausedByOutput: Bool { allowsMicrophone && output }
}

@MainActor
final class AppAudioMute: ObservableObject {
    static let shared = AppAudioMute()
    private static let microphoneKey = "appAudio.microphoneMuted.v1"
    private static let outputKey = "appAudio.outputMuted.v1"

    @Published private(set) var state: AppAudioMuteState
    private let preferences: UserDefaults
    private let updates = PassthroughSubject<AppAudioMuteState, Never>()
    var changes: AnyPublisher<AppAudioMuteState, Never> { updates.eraseToAnyPublisher() }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        state = AppAudioMuteState(microphone: preferences.bool(forKey: Self.microphoneKey),
                                  output: preferences.bool(forKey: Self.outputKey))
    }

    func setMicrophoneMuted(_ muted: Bool) {
        var next = state
        next.microphone = muted
        apply(next, key: Self.microphoneKey, value: muted)
    }

    func refreshMicrophoneAuthorization() {
        objectWillChange.send()
        updates.send(state)
    }

    func setOutputMuted(_ muted: Bool) {
        var next = state
        next.output = muted
        apply(next, key: Self.outputKey, value: muted)
    }

    private func apply(_ next: AppAudioMuteState, key: String, value: Bool) {
        guard next != state else { return }
        state = next
        preferences.set(value, forKey: key)
        updates.send(next)
        // Emit once after every connection has applied the global change.
        guard self === Self.shared else { return }
        let event: SoundEvent = key == Self.outputKey
            ? (value ? .speakerMuted : .speakerUnmuted)
            : (value ? .micMuted : .micUnmuted)
        SoundPackLibrary.shared.play(event, outputDeviceUID: nil)
    }
}
