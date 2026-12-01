import SwiftUI

struct VoiceMenu: View {
    @ObservedObject var audio: VoiceAudio
    @ObservedObject private var whisperReception = WhisperReception.shared
    var includesMuteControls = true
    #if os(macOS)
    @ObservedObject private var hotKey = TalkHotKey.shared
    @ObservedObject private var whisperHotKey = TalkHotKey.whisper

    @ViewBuilder
    private func deviceMenu(_ side: DeviceSide) -> some View {
        let selection = audio.devices
        let options = selection.inventory?.devices[side] ?? []
        let uid = selection.preferred[side]
        let active = side == .input ? audio.hasInputRoute : audio.hasOutputRoute
        Menu(side == .input ? "Input device" : "Output device") {
            Picker("Preferred device", selection: Binding(get: { uid }, set: { audio.selectDevice(side, uid: $0) })) {
                Text("Follow system default").tag(nil as String?)
                ForEach(options, id: \.uid) { device in
                    Text(verbatim: device.name).tag(Optional(device.uid))
                }
                if let uid, !options.contains(where: { $0.uid == uid }) {
                    Text("\(selection.savedNames[side] ?? uid) (unavailable)").tag(Optional(uid))
                }
            }
            .pickerStyle(.inline)
            Divider()
            if let device = selection.actual[side] {
                Text("Current device: \(device.name)")
            } else if active {
                Text("Current device: Unknown")
            } else {
                Text("Current device: Inactive")
            }
            if selection.inventory == nil {
                Button("Retry device discovery", action: audio.refreshDevices)
            }
        }
    }
    #endif

    var body: some View {
        Picker("Transmission mode", selection: Binding(get: { audio.captureMode }, set: audio.setCaptureMode)) {
            ForEach(VoiceCaptureMode.allCases, id: \.self) { mode in
                Text(mode.label).tag(mode)
            }
        }
        Toggle("Block incoming whispers on this device", isOn: $whisperReception.isBlocked)
        #if os(macOS)
        deviceMenu(.input)
        deviceMenu(.output)
        Toggle("Global push to talk (\(hotKey.shortcut.label))", isOn: $audio.globalShortcut)
            .disabled(audio.captureMode != .pushToTalk)
        Toggle("Global whisper (\(whisperHotKey.shortcut.label))", isOn: $audio.globalWhisperShortcut)
            .disabled(audio.captureMode != .pushToTalk)
        if audio.whisperShortcutUnavailable { Text("Whisper shortcut unavailable") }
        if includesMuteControls {
            Button(audio.microphone ? "Mute Microphone" : "Enable Microphone", systemImage: audio.microphone ? "mic" : "mic.slash") {
                Task { await audio.setMicrophone(!audio.microphone) }
            }
            Button(audio.output ? "Mute Output" : "Enable Output", systemImage: audio.output ? "speaker.wave.2" : "speaker.slash", action: audio.toggleOutput)
        }
        #endif
    }
}

#if os(iOS)
private struct VoiceControlIcon: View {
    let title: Text
    let symbol: String
    var color: Color = .primary

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(color)
            .frame(width: 24, height: 24)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(title)
    }
}

private struct DeviceButtons: View {
    @ObservedObject var audio: VoiceAudio

    var body: some View {
        Group {
            Button {
                Task { await audio.setMicrophone(!audio.microphone) }
            } label: {
                VoiceControlIcon(title: Text(audio.microphone ? "Mute Microphone" : "Enable Microphone"),
                                 symbol: audio.microphone ? "mic.fill" : "mic.slash", color: .accentColor)
            }
            Button(action: audio.toggleOutput) {
                VoiceControlIcon(title: Text(audio.output ? "Mute Output" : "Enable Output"),
                                 symbol: audio.output ? "speaker.wave.2.fill" : "speaker.slash", color: .accentColor)
            }
        }
        .disabled(audio.voice == nil)
    }
}
#endif

struct VoiceControls: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var audio: VoiceAudio
    let compact: Bool
    let revealChannel: () -> Void
    var showsDeviceButtons = true
    var whisperControl: WhisperHoldButton? = nil
    @Environment(\.scenePhase) private var phase
    @State private var showingDiagnostics = false
    @State private var showingThreshold = false
    @State private var showingProfiles = false
    @State private var showingRecording = false
    #if os(macOS)
    @State private var audioPopover: AudioPopover?
    @ObservedObject private var hotKey = TalkHotKey.shared
    private enum AudioPopover: Hashable, Identifiable {
        case playbackVolume, talkShortcut, whisperShortcut
        var id: Self { self }
    }
    #endif
    @GestureState private var holding = false
    private var reason: LocalizedStringKey? {
        #if os(iOS)
        if audio.audioInterrupted { return "Audio interrupted." }
        #endif
        if model.reconnecting { return "Reconnecting · talk unavailable" }
        if model.joining { return "Switching channel…" }
        guard let room = model.currentRoom else { return "No current channel" }
        if !room.audioSupported { return "Audio unavailable for this codec" }
        if !room.localMemberHasTalkPower { return "Talk power required" }
        if audio.voice == nil { return "Audio unavailable" }
        if !audio.microphone { return "Microphone off" }
        if !audio.output { return "Output off" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let message = audio.message {
                Text(message).font(.caption).foregroundStyle(audio.standardInput ? Color.secondary : Color.red)
            }
            #if os(iOS)
            if compact {
                if let reason {
                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                compactControls
            } else {
                fullControls
            }
            #else
            fullControls
            #endif
        }
        .padding(.horizontal, horizontalInset).padding(.vertical, 4)
        .background(.bar)
        .onDisappear {
            audio.releaseViewCapture()
            audio.stopRecording()
        }
        .onChange(of: phase) { _, phase in
            if phase != .active { audio.press(false) }
            if phase == .background {
                audio.setContinuousTransmission(false)
                audio.stopRecording()
            }
        }
        .sheet(isPresented: $showingDiagnostics) { VoiceDiagnosticsView(audio: audio) }
        .sheet(isPresented: $showingProfiles) { CaptureProfilesView(audio: audio) }
        .sheet(isPresented: $showingRecording) {
            VoiceRecordingView(audio: audio) {
                guard let session = model.connectedSession, let channel = model.currentChannel else { return }
                audio.startRecording(session: session, generation: model.generation, channel: channel)
            }
        }
        .popover(isPresented: $showingThreshold) {
            VStack(alignment: .leading) {
                LabeledContent("Activation threshold", value: "\(Int(audio.threshold)) dBFS")
                Slider(value: $audio.threshold, in: -70 ... -10, step: 1)
                    .accessibilityLabel("Activation threshold")
                    .disabled(audio.calibrating)
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    ProgressView(value: max(0, min(70, audio.reading.level + 70)), total: 70)
                        .accessibilityLabel("Microphone level")
                }
                if audio.calibrating {
                    ProgressView("Stay quiet for three seconds")
                    Button("Cancel", action: { audio.cancelCalibration() })
                } else {
                    Button("Calibrate automatically", action: audio.calibrateActivation).disabled(reason != nil)
                    if audio.calibrationFailed {
                        Text("Could not measure a quiet input level. Try again.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding().frame(width: 260).presentationCompactAdaptation(.popover)
        }
        .onChange(of: showingThreshold) { _, showing in if !showing { audio.cancelCalibration() } }
    }

    private var horizontalInset: CGFloat {
        #if os(iOS)
        compact ? 8 : 12
        #else
        12
        #endif
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 1) {
            Button(action: revealChannel) {
                Label(model.currentRoom?.name ?? model.server, systemImage: "person.wave.2")
                    .font(.headline).lineLimit(1)
            }.buttonStyle(.plain).accessibilityHint("Show current channel")
            HStack(spacing: 6) {
                if let reason { Text(reason) }
                #if os(macOS)
                let shortcut = hotKey.shortcut.label
                if !audio.globalShortcut { Text("\(shortcut) off") }
                else if !audio.microphone { Text("\(shortcut) paused · microphone off") }
                else if audio.shortcutUnavailable || reason != nil || audio.captureMode != .pushToTalk { Text("\(shortcut) unavailable") }
                else { Text("\(shortcut) ready") }
                #endif
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    private var fullControls: some View {
        HStack {
            status
            Spacer(minLength: 4)
            audioControls
            whisperControl
            talk
        }
    }

    #if os(iOS)
    private var compactControls: some View {
        CompactVoiceControlsLayout {
            HStack(spacing: 0) {
                channelRevealButton
                audioControls
            }
            HStack(spacing: 4) {
                whisperControl
                talk
            }
        }
    }

    private var channelRevealButton: some View {
        Button(action: revealChannel) {
            VoiceControlIcon(title: Text(verbatim: model.currentRoom?.name ?? model.server), symbol: "person.wave.2")
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: model.currentRoom?.name ?? model.server))
        .accessibilityHint("Show current channel")
    }
    #endif

    private var audioControls: some View {
        HStack(spacing: 0) {
            #if os(iOS)
            if showsDeviceButtons {
                DeviceButtons(audio: audio)
                    .buttonStyle(.borderless)
                    .disabled(model.reconnecting)
            }
            #endif
            settings
        }
        .labelStyle(.iconOnly)
    }

    private var settings: some View {
        Menu {
            VoiceMenu(audio: audio, includesMuteControls: false)
            #if os(macOS)
            Button("Voice playback volume", systemImage: "speaker.wave.2") { audioPopover = .playbackVolume }
            Button("Push-to-talk shortcut…", systemImage: "keyboard") { audioPopover = .talkShortcut }
            Button("Whisper shortcut…", systemImage: "ear") { audioPopover = .whisperShortcut }
            #endif
            if audio.voiceActivated { Button("Activation threshold") { showingThreshold = true } }
            Button("Capture profiles", systemImage: "slider.horizontal.3") { showingProfiles = true }
            Divider()
            Button("Call recording", systemImage: "record.circle") { showingRecording = true }
            Button("Voice diagnostics") { showingDiagnostics = true }
        } label: {
            #if os(iOS)
            VoiceControlIcon(title: Text(audio.recordingActive ? "Recording" : "Audio"),
                             symbol: audio.recordingActive ? "record.circle.fill" : "slider.horizontal.3",
                             color: audio.recordingActive ? .red : .primary)
            #else
            Label(audio.recordingActive ? "Recording" : "Audio",
                  systemImage: audio.recordingActive ? "record.circle.fill" : "slider.horizontal.3")
                .foregroundStyle(audio.recordingActive ? Color.red : Color.primary)
            #endif
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .disabled(audio.voice == nil || model.reconnecting)
        #if os(macOS)
        .popover(item: $audioPopover) { item in
            switch item {
            case .playbackVolume: MacVoicePlaybackVolumeControl()
            case .talkShortcut: TalkShortcutControl()
            case .whisperShortcut: TalkShortcutControl(kind: .whisper)
            }
        }
        #endif
    }

    @ViewBuilder private var talk: some View {
        if audio.captureMode == .continuous {
            let armed = audio.continuousArmed
            let unavailable = reason != nil && !armed
            Button {
                audio.setContinuousTransmission(!armed)
            } label: {
                talkLabel(armed ? "Stop transmitting" : "Start transmitting")
                    .foregroundStyle(unavailable ? Color.secondary : Color.white)
                    .background(armed ? AnyShapeStyle(.red) :
                        unavailable ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.accentColor), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(unavailable)
        } else if audio.voiceActivated {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let transmitting = reason == nil && audio.reading.active && audio.voice?.isLocallySpeaking() == true
                talkLabel(transmitting ? "Talking…" : "Voice activation")
            }
        } else {
            TimelineView(.animation(minimumInterval: 0.15, paused: !audio.talking)) { _ in
                let transmitting = audio.talking && audio.voice?.isLocallySpeaking() == true
                talkLabel(transmitting ? "Talking…" : audio.talking ? "Ready to speak" : "Hold to Talk")
                    .foregroundStyle(reason == nil ? Color.white : Color.secondary)
                    .background(transmitting ? AnyShapeStyle(.green) : reason == nil ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Capsule())
            }
                .contentShape(Capsule())
                .overlay {
                    if audio.talking { Capsule().strokeBorder(.primary.opacity(0.4), lineWidth: 2) }
                }
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($holding) { _, pressed, _ in pressed = true })
                .onChange(of: holding) { _, pressed in audio.press(pressed && reason == nil) }
                .accessibilityAddTraits(.isButton)
                #if os(iOS)
                .accessibilityDirectTouch(true, options: .silentOnTouch)
                #endif
                .accessibilityHint(reason ?? "Hold to transmit")
                .disabled(reason != nil)
        }
    }

    private func talkLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.callout.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 8)
            .frame(width: 112, height: 44)
    }
}

#if os(iOS)
// Keep both groups intact if the optional whisper control makes the compact row too wide.
private struct CompactVoiceControlsLayout: Layout {
    private let spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[1].sizeThatFits(.unspecified)
        let rowWidth = leading.width + spacing + trailing.width
        let width = max(proposal.width ?? rowWidth, leading.width, trailing.width)
        let height = width >= rowWidth ? max(leading.height, trailing.height) : leading.height + spacing + trailing.height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[1].sizeThatFits(.unspecified)
        let fitsOneRow = bounds.width >= leading.width + spacing + trailing.width
        subviews[0].place(at: CGPoint(x: bounds.minX, y: fitsOneRow ? bounds.midY : bounds.minY + leading.height / 2),
                          anchor: .leading, proposal: ProposedViewSize(leading))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: fitsOneRow ? bounds.midY : bounds.maxY - trailing.height / 2),
                          anchor: .trailing, proposal: ProposedViewSize(trailing))
    }
}
#endif

#if os(macOS)
private struct MacVoicePlaybackVolumeControl: View {
    @ObservedObject private var volume = MacVoicePlaybackVolume.shared

    var body: some View {
        VStack(alignment: .leading) {
            LabeledContent("Voice playback volume") {
                Text(volume.gain, format: .percent.precision(.fractionLength(0)))
            }
            Slider(value: Binding(get: { volume.gain }, set: volume.setGain), in: 0...1, step: 0.01)
                .accessibilityLabel("Voice playback volume")
        }
        .padding()
        .frame(width: 260)
    }
}
#endif
