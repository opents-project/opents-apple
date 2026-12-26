import Combine
import Foundation

@main
struct AppAudioMuteCheck {
    @MainActor
    static func main() {
        let suite = "OpenTS.AppAudioMuteCheck.\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }

        for microphone in [true, false] {
            for output in [true, false] {
                let state = AppAudioMuteState(microphone: microphone, output: output)
                precondition(state.pausedByOutput == (output && !microphone))
            }
        }
        let shared = AppAudioMute(preferences: preferences)
        var selected: [AppAudioMuteState] = [shared.state]
        var background: [AppAudioMuteState] = [shared.state]
        let selectedObservation = shared.changes.sink { selected.append($0) }
        let backgroundObservation = shared.changes.sink { background.append($0) }

        precondition(shared.state.allowsMicrophone && shared.state.allowsOutput)
        shared.setMicrophoneMuted(true)
        shared.setOutputMuted(true)
        shared.setMicrophoneMuted(true)
        precondition(selected == background)
        precondition(selected.count == 3)
        precondition(!selected.last!.allowsMicrophone && !selected.last!.allowsOutput)

        // A new or reconnected consumer reads the already-muted state before opening audio.
        var newConnection = shared.state
        let newObservation = shared.changes.sink { newConnection = $0 }
        precondition(!newConnection.allowsMicrophone && !newConnection.allowsOutput)
        let reopened = AppAudioMute(preferences: preferences)
        precondition(reopened.state == newConnection)

        shared.setMicrophoneMuted(false)
        precondition(newConnection.allowsMicrophone && !newConnection.allowsOutput)
        shared.setOutputMuted(false)
        precondition(newConnection.allowsMicrophone && newConnection.allowsOutput)
        precondition(selected == background && selected.last == newConnection)

        let count = selected.count
        shared.refreshMicrophoneAuthorization()
        precondition(selected.count == count + 1 && selected.last == newConnection)
        withExtendedLifetime((selectedObservation, backgroundObservation, newObservation)) {}
        print("Global audio mute: selected, background, new, persisted and permission refresh checks passed")
    }
}
