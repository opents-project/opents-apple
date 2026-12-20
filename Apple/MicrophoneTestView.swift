import SwiftUI
#if os(iOS)
import AVFoundation
import Combine
#endif

struct MicrophoneTestView: View {
    @StateObject private var test: MicrophoneTest
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    private let settingsAudio: VoiceAudio?
    private let showsAudioSettings: Bool
    private let embedded: Bool
    @ObservedObject private var playbackVolume = VoicePlaybackVolume.shared
    @AppStorage(VoiceProcessingSettings.automaticGainKey) private var automaticGain = true
    @AppStorage(VoiceProcessingSettings.levelKey) private var duckingLevel = VoiceProcessingSettings.currentLevel
    @AppStorage(VoiceProcessingSettings.adaptiveKey) private var adaptiveDucking = false
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #else
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var playbackSliderWidth: CGFloat = 0
    @AppStorage(MicrophoneInputMode.key) private var mobileInputMode = MicrophoneInputMode.systemProcessing
    @AppStorage(MicrophoneCapture.preferredInputKey) private var preferredInputUID = ""
    @State private var mobileInputDevices: [AVAudioSessionPortDescription] = []
    @State private var currentMobileInput: String?
    @State private var currentMobileOutput: String?
    @State private var connectedInputMode: MicrophoneInputMode?
    #endif

    init(settingsAudio: VoiceAudio? = nil, showsAudioSettings: Bool = false, embedded: Bool = false) {
        self.embedded = embedded
        self.settingsAudio = settingsAudio
        self.showsAudioSettings = showsAudioSettings
        #if os(iOS)
        if let settingsAudio {
            _test = StateObject(wrappedValue: MicrophoneTest(makeSource: { ConnectedMicrophoneTestSource(audio: settingsAudio) }))
        } else {
            _test = StateObject(wrappedValue: MicrophoneTest())
        }
        #else
        _test = StateObject(wrappedValue: MicrophoneTest())
        #endif
    }

    #if os(macOS)
    private func refreshMacAudioSettings() {
        test.refreshInputDevices()
        guard showsAudioSettings else { return }
        test.selectInputMode(settingsAudio?.macMicrophoneInputMode ?? MicrophoneInputMode.saved)
        let selection = settingsAudio?.devices ?? MacDeviceSelection()
        test.selectInputDevice(selection.preferred[.input])
        test.selectOutputDevice(selection.preferred[.output])
    }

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

    private func chooseMode(_ mode: MicrophoneInputMode) {
        if showsAudioSettings {
            if let settingsAudio { settingsAudio.setMicrophoneInputMode(mode) }
            else { UserDefaults.standard.set(mode.rawValue, forKey: MicrophoneInputMode.key) }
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
    #else
    private func refreshMobileRoutes() {
        let session = AVAudioSession.sharedInstance()
        mobileInputDevices = session.availableInputs ?? []
        currentMobileInput = session.currentRoute.inputs.first?.localizedPortName
        currentMobileOutput = session.currentRoute.outputs.first?.localizedPortName
    }

    private var mobileRouteChanges: AnyPublisher<Notification, Never> {
        let center = NotificationCenter.default
        let routes = center.publisher(for: AVAudioSession.routeChangeNotification)
        if #available(iOS 26, *) {
            return routes.merge(with: center.publisher(for: AVAudioSession.availableInputsChangeNotification))
                .eraseToAnyPublisher()
        }
        return routes.eraseToAnyPublisher()
    }

    private var connectedModeChanges: AnyPublisher<MicrophoneInputMode?, Never> {
        settingsAudio?.$microphoneInputModeInUse.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()
    }

    private func changeMobileInput(_ update: () -> Void) {
        if settingsAudio != nil {
            test.stopPlayback()
            update()
            return
        }
        let restart = test.state == .running
        if restart { test.stop() }
        update()
        if restart { test.start() }
    }

    private func processingChanged() {
        settingsAudio?.refreshOtherAudioDucking()
        test.refreshVoiceProcessingSettings()
    }
    #endif

    private var requestedInputMode: MicrophoneInputMode {
        #if os(macOS)
        test.inputMode
        #else
        mobileInputMode
        #endif
    }

    private var microphoneModePicker: some View {
        #if os(macOS)
        let selection = Binding(get: { test.inputMode }, set: chooseMode)
        #else
        let selection = $mobileInputMode
        #endif
        return Picker("Microphone Input Mode", selection: selection) {
            Text("System Call Mode (Echo Cancellation)").tag(MicrophoneInputMode.systemProcessing)
            Text("Standard Microphone Input").tag(MicrophoneInputMode.standard)
        }
    }

    @ViewBuilder private var voiceProcessingControls: some View {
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
                Text("System Default Ducking").tag(VoiceProcessingSettings.Level.systemDefault)
                Text("Minimum Ducking").tag(VoiceProcessingSettings.Level.minimum)
                Text("Medium Ducking").tag(VoiceProcessingSettings.Level.medium)
                Text("Maximum Ducking").tag(VoiceProcessingSettings.Level.maximum)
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

    private var meterRefreshInterval: TimeInterval {
        #if os(macOS)
        1.0 / 30
        #else
        0.1
        #endif
    }

    private var playbackVolumeRow: some View {
        #if os(macOS)
        LabeledContent {
            playbackSlider.frame(width: 180)
            playbackPercent
        } label: {
            Text("Voice playback volume")
        }
        #else
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Voice playback volume") { playbackPercent }
            playbackSlider
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { playbackSliderWidth = $0 }
                .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                    let thumbInset: CGFloat = 12
                    let trackWidth = playbackSliderWidth - 2 * thumbInset
                    guard trackWidth > 0 else { return }
                    let fraction = Double((tap.location.x - thumbInset) / trackWidth)
                    playbackVolume.setGain(layoutDirection == .rightToLeft ? 1 - fraction : fraction)
                })
        }
        #endif
    }

    private var playbackSlider: some View {
        Slider(value: Binding(get: { playbackVolume.gain }, set: playbackVolume.setGain), in: 0...1)
            .accessibilityLabel("Voice playback volume")
    }

    private var playbackPercent: some View {
        Text(1.0, format: .percent.precision(.fractionLength(0)))
            .hidden()
            .overlay(alignment: .trailing) {
                Text(playbackVolume.gain, format: .percent.precision(.fractionLength(0)))
            }
            .monospacedDigit()
            .accessibilityHidden(true)
    }

    var body: some View {
        presentation
        #if os(macOS)
        .onAppear(perform: refreshMacAudioSettings)
        .onChange(of: appearsActive) { _, active in
            // Audio settings may also have changed in the other window.
            if active { refreshMacAudioSettings() }
        }
        #else
        .onAppear(perform: refreshMobileRoutes)
        .onReceive(mobileRouteChanges.receive(on: DispatchQueue.main)) { _ in refreshMobileRoutes() }
        .onReceive(connectedModeChanges) { mode in
            connectedInputMode = mode
            refreshMobileRoutes()
        }
        .onChange(of: test.state) { _, _ in refreshMobileRoutes() }
        .onChange(of: mobileInputMode) { _, _ in
            changeMobileInput { settingsAudio?.refreshMicrophoneInputMode() }
        }
        .onChange(of: preferredInputUID) { _, _ in
            changeMobileInput { settingsAudio?.refreshPreferredMicrophoneInput() }
        }
        #endif
        .onChange(of: automaticGain) { _, _ in processingChanged() }
        .onChange(of: duckingLevel) { _, _ in processingChanged() }
        .onChange(of: adaptiveDucking) { _, _ in processingChanged() }
        .onDisappear { test.stop() }
        .onChange(of: phase) { _, value in if value == .background { test.stop() } }
    }

    @ViewBuilder private var presentation: some View {
        #if os(macOS)
        if embedded {
            audioForm
        } else {
            sheet
                .frame(minWidth: 520, minHeight: showsAudioSettings ? 540 : 400)
        }
        #else
        sheet
        #endif
    }

    private var sheet: some View {
        NavigationStack {
            audioForm
                .navigationTitle(showsAudioSettings ? Text("Audio Settings") : Text("Microphone test"))
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { test.stop(); dismiss() } } }
        }
    }

    private var audioForm: some View {
        Form {
            #if os(macOS)
            Section("Input") {
                microphoneModePicker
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
            }
            if test.inputMode == .systemProcessing, test.actualInputMode != .standard {
                Section("Voice Processing") { voiceProcessingControls }
            }
            Section("Output") {
                Picker("Output device", selection: Binding(get: { test.outputUID }, set: { chooseDevice(.output, uid: $0) })) {
                    Text("Follow system default").tag(nil as String?)
                    ForEach(test.outputDevices, id: \.uid) { device in
                        Text(verbatim: device.name).tag(Optional(device.uid))
                    }
                }
                if showsAudioSettings {
                    playbackVolumeRow
                }
            }
            #else
            if showsAudioSettings {
                Section {
                    microphoneModePicker
                    Picker("Input device", selection: $preferredInputUID) {
                        Text("Follow system default").tag("")
                        if !preferredInputUID.isEmpty, !mobileInputDevices.contains(where: { $0.uid == preferredInputUID }) {
                            Text("Preferred input unavailable").tag(preferredInputUID)
                        }
                        ForEach(mobileInputDevices, id: \.uid) { device in
                            Text(verbatim: device.localizedPortName).tag(device.uid)
                        }
                    }
                    .disabled(mobileInputDevices.isEmpty)
                    if let currentMobileInput, test.state != .running {
                        Text("Current device: \(currentMobileInput)")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if mobileInputMode == .systemProcessing,
                       (test.actualInputMode ?? connectedInputMode) != .standard {
                        voiceProcessingControls
                    }
                    if mobileInputMode == .systemProcessing, connectedInputMode == .standard,
                       test.state != .running {
                        Text("Voice processing unavailable. Using standard microphone input.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    if mobileInputDevices.isEmpty {
                        Text("Start the microphone test to list available input devices.")
                    }
                }
                Section {
                    if let currentMobileOutput {
                        LabeledContent("Output device", value: currentMobileOutput)
                    }
                    if let settingsAudio { SpeakerOutputSetting(audio: settingsAudio) }
                    playbackVolumeRow
                }
                if UIDevice.current.userInterfaceIdiom == .phone {
                    Section { PhoneSoundSettingsLink() }
                        .disabled(test.state == .requesting || test.state == .starting || test.state == .running)
                }
            }
            #endif
            Section {
                switch test.state {
                case .running:
                    #if os(iOS)
                    if let name = currentMobileInput ?? test.inputName {
                        LabeledContent("Input device", value: name)
                    }
                    #else
                    if let name = test.inputName {
                        Text("Current device: \(name)")
                    }
                    #endif
                    if requestedInputMode == .systemProcessing, test.actualInputMode == .standard {
                        Text("Voice processing unavailable. Using standard microphone input.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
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
            } header: {
                #if os(macOS)
                Text("Microphone test")
                #endif
            } footer: {
                Text("The last five seconds stay in memory for local playback.")
            }
        }
        .formStyle(.grouped)
    }
}

#if os(iOS)
private struct SpeakerOutputSetting: View {
    @ObservedObject var audio: VoiceAudio

    var body: some View {
        if audio.canToggleSpeaker {
            Button(audio.speakerOverride ? "Use Default Audio Route" : "Use iPhone Loudspeaker",
                   systemImage: audio.speakerOverride ? "speaker.wave.2.fill" : "speaker.wave.2",
                   action: audio.toggleSpeaker)
        }
    }
}
#endif
