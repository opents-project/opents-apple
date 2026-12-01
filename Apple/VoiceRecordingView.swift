import SwiftUI

struct VoiceRecordingView: View {
    @ObservedObject var audio: VoiceAudio
    let start: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var exportError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if audio.recordingActive {
                        Button("Stop recording", systemImage: "stop.circle", action: audio.stopRecording)
                    } else if audio.recordingStarting || audio.recordingFinishing {
                        ProgressView()
                    } else if audio.recordingFile != nil {
                        Button("Save recording…", systemImage: "square.and.arrow.down") {
                            exportError = nil
                            exporting = true
                        }
                        Button("Discard recording", role: .destructive, action: audio.discardRecording)
                    } else {
                        Button("Start recording", systemImage: "record.circle", action: start)
                            .disabled(!audio.canRecord)
                    }
                    if let error = exportError ?? audio.recordingError {
                        Text(verbatim: error).foregroundStyle(.red)
                    }
                } footer: {
                    Text("Record received audio and your transmitted microphone to a local WAV file.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Call recording")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .fileMover(isPresented: $exporting, file: audio.recordingFile?.url) { result in
            switch result {
            case .success: audio.discardRecording()
            case .failure(let failure): exportError = failure.localizedDescription
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 210)
        #endif
    }
}
