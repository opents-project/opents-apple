import SwiftUI

struct MicrophoneTestView: View {
    @StateObject private var test = MicrophoneTest()
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    switch test.state {
                    case .running:
                        if let name = test.inputName { LabeledContent("Input device", value: name) }
                        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                            let db = test.level
                            LabeledContent("Microphone level") {
                                if let db { Text(verbatim: "\(Int(db.rounded())) dBFS").monospacedDigit() }
                                else { Text("Waiting for input…") }
                            }
                            ProgressView(value: (db ?? -90) + 90, total: 90)
                                .accessibilityLabel("Microphone level")
                                .accessibilityValue(db.map { Text(verbatim: "\(Int($0.rounded())) dBFS") } ?? Text("Waiting for input…"))
                            if test.receivingOnlyZeros {
                                Text("The microphone is delivering silence. Speak near it or try another input.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Button("Play last five seconds", action: test.playRecentAudio)
                                .disabled(db == nil)
                        }
                        Button("Stop test", action: test.stop)
                    case .playing:
                        Label("Playing microphone sample", systemImage: "speaker.wave.2")
                        Button("Stop playback", action: test.stop)
                    case .requesting, .starting:
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text(test.state == .requesting ? LocalizedStringKey("Requesting microphone access…") : "Starting microphone…")
                            Spacer(minLength: 4)
                            Button("Cancel", action: test.stop).buttonStyle(.borderless)
                        }
                    case .idle, .failed:
                        if case let .failed(error) = test.state { Text(verbatim: error).foregroundStyle(.red) }
                        Button("Start test", action: test.start)
                    }
                } footer: {
                    Text("The last five seconds stay in memory for local playback.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Microphone test")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { test.stop(); dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 240)
        #endif
        .onDisappear { test.stop() }
        .onChange(of: phase) { _, value in if value == .background { test.stop() } }
    }
}
