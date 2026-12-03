import SwiftUI

struct MicrophoneTestView: View {
    @StateObject private var test = MicrophoneTest()
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    var settingsAudio: VoiceAudio? = nil
    var showsAudioSettings = false
    @ObservedObject private var playbackVolume = MacVoicePlaybackVolume.shared
    @AppStorage(MacAudioDucking.automaticGainKey) private var automaticGain = true
    @AppStorage(MacAudioDucking.levelKey) private var duckingLevel = MacAudioDucking.currentLevel
    @AppStorage(MacAudioDucking.adaptiveKey) private var adaptiveDucking = false
    private func chooseDevice(_ side: DeviceSide, uid: String?) {
        if showsAudioSettings {
            if let settingsAudio {
                settingsAudio.selectDevice(side, uid: uid)
            } else {
                var selection = MacDeviceSelection()
                selection.inventory = MacAudioHardware.inventory()
                selection.choose(side, uid: uid)
            }
        }
        if side == .input { test.selectInputDevice(uid) }
        else { test.selectOutputDevice(uid) }
    }

    private func chooseMode(_ mode: MacMicrophoneInputMode) {
        if showsAudioSettings {
            if let settingsAudio { settingsAudio.setMacMicrophoneInputMode(mode) }
            else { UserDefaults.standard.set(mode.rawValue, forKey: MacMicrophoneInputMode.key) }
        }
        test.selectInputMode(mode)
    }

    private func processingChanged() {
        settingsAudio?.refreshOtherAudioDucking()
        if test.state == .running {
            test.stop()
            test.start()
        }
    }
    #endif

    private var meterRefreshInterval: TimeInterval {
        #if os(macOS)
        1.0 / 30
        #else
        0.1
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                #if os(macOS)
                Section {
                    Picker("Microphone Input Mode", selection: Binding(get: { test.inputMode }, set: chooseMode)) {
                        Text("System Call Mode (Echo Cancellation)").tag(MacMicrophoneInputMode.systemProcessing)
                        Text("Standard Microphone Input").tag(MacMicrophoneInputMode.standard)
                    }
                    let followsSystemInput = test.inputMode == .systemProcessing
                    Picker(selection: Binding(get: { followsSystemInput ? nil : test.inputUID },
                                              set: { chooseDevice(.input, uid: $0) })) {
                        Text("Follow system default").tag(nil as String?)
                        ForEach(test.inputDevices, id: \.uid) { device in
                            Text(verbatim: device.name).tag(Optional(device.uid))
                        }
                    } label: {
                        Text("Input device")
                            .foregroundStyle(followsSystemInput ? .tertiary : .primary)
                    }
                    .disabled(followsSystemInput)
                    if test.inputMode == .systemProcessing, test.actualInputMode != .standard {
                        Toggle(isOn: $automaticGain) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Automatic Gain Control")
                                Text("Automatically adjusts microphone volume to keep your voice level steady.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("Automatic Gain Control")
                        .accessibilityHint("Automatically adjusts microphone volume to keep your voice level steady.")
                        if showsAudioSettings {
                            Picker("Other App Audio Ducking", selection: $duckingLevel) {
                                Text("System Default Ducking").tag(MacAudioDucking.Level.systemDefault)
                                Text("Minimum Ducking").tag(MacAudioDucking.Level.minimum)
                                Text("Medium Ducking").tag(MacAudioDucking.Level.medium)
                                Text("Maximum Ducking").tag(MacAudioDucking.Level.maximum)
                            }
                            Toggle(isOn: $adaptiveDucking) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Adaptive Ducking")
                                    Text("Automatically lowers the volume of other apps when someone speaks.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityLabel("Adaptive Ducking")
                            .accessibilityHint("Automatically lowers the volume of other apps when someone speaks.")
                        }
                    }
                }
                Section {
                    Picker("Output device", selection: Binding(get: { test.outputUID }, set: { chooseDevice(.output, uid: $0) })) {
                        Text("Follow system default").tag(nil as String?)
                        ForEach(test.outputDevices, id: \.uid) { device in
                            Text(verbatim: device.name).tag(Optional(device.uid))
                        }
                    }
                    if showsAudioSettings {
                        LabeledContent("Voice playback volume") {
                            Slider(value: Binding(get: { playbackVolume.gain }, set: playbackVolume.setGain),
                                   in: 0...1)
                                .frame(width: 120)
                                .accessibilityLabel("Voice playback volume")
                            Text(1.0, format: .percent.precision(.fractionLength(0)))
                                .hidden()
                                .overlay(alignment: .trailing) {
                                    Text(playbackVolume.gain, format: .percent.precision(.fractionLength(0)))
                                }
                                .monospacedDigit()
                                .accessibilityHidden(true)
                        }
                    }
                }
                #endif
                Section {
                    switch test.state {
                    case .running:
                        if let name = test.inputName {
                            #if os(macOS)
                            Text("Current device: \(name)")
                            #else
                            LabeledContent("Input device", value: name)
                            #endif
                        }
                        #if os(macOS)
                        if test.inputMode == .systemProcessing, test.actualInputMode == .standard {
                            Text("Voice processing unavailable. Using standard microphone input.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        #endif
                        TimelineView(.periodic(from: .now, by: meterRefreshInterval)) { _ in
                            let db = test.level
                            LabeledContent("Microphone level") {
                                if let db { Text(verbatim: "\(Int(db.rounded())) dBFS").monospacedDigit() }
                                else { Text("Waiting for input…") }
                            }
                            Group {
                                #if os(macOS)
                                GeometryReader { geometry in
                                    let fraction = min(1, max(0, ((db ?? -90) + 90) / 90))
                                    Capsule().fill(.quaternary)
                                        .overlay(alignment: .leading) {
                                            Capsule().fill(.tint)
                                                .frame(width: geometry.size.width * CGFloat(fraction))
                                        }
                                }
                                .frame(height: 6)
                                .transaction { $0.animation = nil; $0.disablesAnimations = true }
                                .accessibilityElement(children: .ignore)
                                #else
                                ProgressView(value: (db ?? -90) + 90, total: 90)
                                #endif
                            }
                                .accessibilityLabel("Microphone level")
                                .accessibilityValue(db.map { Text(verbatim: "\(Int($0.rounded())) dBFS") } ?? Text("Waiting for input…"))
                            if test.receivingOnlyZeros {
                                Text("The microphone is delivering silence. Speak near it or try another input.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if test.isPlaying {
                                Label("Playing microphone sample", systemImage: "speaker.wave.2")
                                Button("Stop playback", action: test.stopPlayback)
                            } else {
                                Button("Play last five seconds", action: test.playRecentAudio)
                                    .disabled(db == nil)
                            }
                        }
                        if let error = test.playbackError {
                            Text(verbatim: error).foregroundStyle(.red)
                        }
                        Button("Stop test", action: test.stop)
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
            #if os(macOS)
            .navigationTitle(showsAudioSettings ? Text("Audio Settings") : Text("Microphone test"))
            #else
            .navigationTitle("Microphone test")
            #endif
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { test.stop(); dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 470, minHeight: showsAudioSettings ? 510 : 400)
        .onAppear {
            test.refreshInputDevices()
            if showsAudioSettings {
                let selection = settingsAudio?.devices ?? MacDeviceSelection()
                test.selectInputDevice(selection.preferred[.input])
                test.selectOutputDevice(selection.preferred[.output])
            }
        }
        .onChange(of: automaticGain) { _, _ in processingChanged() }
        .onChange(of: duckingLevel) { _, _ in processingChanged() }
        .onChange(of: adaptiveDucking) { _, _ in processingChanged() }
        #endif
        .onDisappear { test.stop() }
        .onChange(of: phase) { _, value in if value == .background { test.stop() } }
    }
}
