import SwiftUI

struct ChannelSoundSettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                ForEach(ChannelSound.allCases, id: \.self) { cue in
                    ChannelSoundToggle(cue: cue)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Event Sounds")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 360, height: 300)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}

private struct ChannelSoundToggle: View {
    let cue: ChannelSound
    @AppStorage private var enabled: Bool

    init(cue: ChannelSound) {
        self.cue = cue
        _enabled = AppStorage(wrappedValue: true, cue.preferenceKey)
    }

    var body: some View {
        Toggle(title, isOn: $enabled)
    }

    private var title: LocalizedStringKey {
        switch cue {
        case .connected: "Server connection sound"
        case .disconnected: "Server disconnection sound"
        case .channelChanged: "Channel switch sound"
        case .memberJoined: "Member joins current channel"
        case .memberLeft: "Member leaves current channel"
        }
    }
}
