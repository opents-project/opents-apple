import SwiftUI

struct VoiceMenu: View {
    @ObservedObject var audio: VoiceAudio
    @ObservedObject private var whisperReception = WhisperReception.shared
    var includesMuteControls = true
    var showActivationThreshold: (() -> Void)?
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
        .pickerStyle(.inline)
        if audio.voiceActivated, let showActivationThreshold {
            Button("Activation threshold · \(Int(audio.threshold)) dBFS", systemImage: "chevron.forward",
                   action: showActivationThreshold)
        }
        Divider()
        #if os(iOS)
        if audio.canToggleSpeaker {
            Button(audio.speakerOverride ? "Turn Speaker Off" : "Turn Speaker On",
                   systemImage: audio.speakerOverride ? "speaker.wave.2.fill" : "speaker.wave.2",
                   action: audio.toggleSpeaker)
        }
        #endif
        Toggle("Block incoming whispers on this device", isOn: $whisperReception.isBlocked)
        #if os(macOS)
        deviceMenu(.input)
        deviceMenu(.output)
        Toggle("Global push to talk (\(hotKey.shortcut.label))", isOn: $audio.globalShortcut)
            .disabled(audio.captureMode != .pushToTalk)
        Toggle("Global whisper (\(whisperHotKey.shortcut.label))", isOn: $audio.globalWhisperShortcut)
            .disabled(!audio.captureMode.allowsWhisper)
        if audio.whisperShortcutUnavailable { Text("Whisper shortcut unavailable") }
        if includesMuteControls {
            ConnectionAudioActions(audio: audio, inMenu: true)
        }
        #endif
    }
}

private struct VoiceInputLevel: View {
    let level: Double
    let threshold: Double

    var body: some View {
        LabeledContent("Current input") {
            Text("\(Int(level)) dBFS").monospacedDigit()
        }
        GeometryReader { geometry in
            let width = geometry.size.width
            Capsule().fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule().fill(.tint).frame(width: width * fraction(level))
                }
                .overlay(alignment: .leading) {
                    Capsule().fill(.primary)
                        .frame(width: 2)
                        .offset(x: max(0, width - 2) * fraction(threshold))
                }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private func fraction(_ value: Double) -> CGFloat {
        let range = VoiceAudio.thresholdRange
        return CGFloat(min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound))))
    }
}

private struct VoiceControlIcon: View {
    let title: Text
    let symbol: String
    var color: Color = .primary

    var body: some View {
        Image(systemName: symbol)
            #if os(iOS)
            .font(.system(size: 18, weight: .medium))
            .frame(width: 44, height: 44)
            #else
            .font(.system(size: 14, weight: .medium))
            .frame(width: 28, height: 30)
            #endif
            .foregroundStyle(color)
            .contentShape(Rectangle())
            .accessibilityLabel(title)
    }
}

struct ConnectionAudioActions: View {
    @ObservedObject var audio: VoiceAudio
    var connectionName: String? = nil
    var reconnecting = false
    var inMenu = false

    private var available: Bool { audio.voice != nil && !reconnecting }

    var body: some View {
        let microphone = audio.microphoneEnabledForTab
        let output = audio.outputEnabledForTab
        #if os(iOS)
        let micIcon = microphone ? "mic.fill" : "mic.slash.fill"
        let outputIcon = output ? "speaker.wave.2.fill" : "speaker.slash.fill"
        #else
        let micIcon = microphone ? "mic" : "mic.slash"
        let outputIcon = output ? "speaker.wave.2" : "speaker.slash"
        #endif
        action(microphone ? "Mute Microphone" : "Enable Microphone", icon: micIcon, enabled: microphone,
               unavailableTitle: "Microphone unavailable", unavailableIcon: "mic.badge.xmark") {
            Task { await audio.setMicrophone(!microphone) }
        }
        action(output ? "Mute output and pause voice" : "Enable Output", icon: outputIcon, enabled: output,
               unavailableTitle: "Output unavailable", unavailableIcon: "speaker.slash", perform: audio.toggleOutput)
    }

    @ViewBuilder private func action(_ title: LocalizedStringKey, icon: String, enabled: Bool,
                                     unavailableTitle: LocalizedStringKey, unavailableIcon: String,
                                     perform: @escaping () -> Void) -> some View {
        if inMenu {
            Button(title, systemImage: icon, action: perform)
                .disabled(!available)
        } else {
            #if os(iOS)
            Button(action: perform) {
                VoiceControlIcon(title: Text(available ? title : unavailableTitle),
                                 symbol: available ? icon : unavailableIcon,
                                 color: available && enabled ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .accessibilityHint(connectionName.map { Text("Connection: \($0)") } ?? Text(""))
            .disabled(!available)
            #else
            Button(action: perform) {
                VoiceControlIcon(title: Text(title), symbol: icon,
                                 color: available && enabled ? .accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .help(Text(title))
            .disabled(!available)
            #endif
        }
    }
}

struct VoiceControls: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var audio: VoiceAudio
    let compact: Bool
    let revealChannel: () -> Void
    var whisperControl: WhisperHoldButton? = nil
    @Environment(\.scenePhase) private var phase
    @State private var showingDiagnostics = false
    @State private var showingThreshold = false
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
    @State private var accessibleHolding = false
    private var reason: LocalizedStringKey? { unavailableReason() }
    private var compactTalkStatus: LocalizedStringKey? { compact ? unavailableReason(short: true) : nil }

    private func unavailableReason(short: Bool = false) -> LocalizedStringKey? {
        #if os(iOS)
        if audio.audioInterrupted { return "Audio interrupted." }
        #endif
        if model.reconnecting { return short ? "Reconnecting…" : "Reconnecting · talk unavailable" }
        if model.joining { return "Switching channel…" }
        guard let room = model.currentRoom else { return "No current channel" }
        if !room.audioSupported { return short ? "Unsupported codec" : "Audio unavailable for this codec" }
        if !room.localMemberHasTalkPower { return "Talk power required" }
        if audio.voice == nil { return "Audio unavailable" }
        if !audio.microphone { return short ? nil : "Microphone off" }
        if !audio.output { return short ? "Output off" : "Output off · voice paused" }
        return nil
    }

    var body: some View {
        Group {
            #if os(iOS)
            if compact || expandsMobileTalk {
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
            accessibleHolding = false
            audio.releaseViewCapture()
            audio.stopRecording()
        }
        .onChange(of: phase) { _, phase in
            if phase != .active {
                accessibleHolding = false
                audio.press(false)
            }
            if phase == .background {
                audio.setContinuousTransmission(false)
                audio.stopRecording()
            }
        }
        .onChange(of: audio.channelTalking) { _, talking in if !talking { releaseAccessibleTalk() } }
        .onChange(of: audio.captureMode) { _, _ in accessibleHolding = false }
        .onChange(of: reason != nil) { _, unavailable in if unavailable { releaseAccessibleTalk() } }
        .onChange(of: model.currentChannel) { _, _ in releaseAccessibleTalk() }
        .sheet(isPresented: $showingDiagnostics) { VoiceDiagnosticsView(audio: audio) }
        .sheet(isPresented: $showingRecording) {
            VoiceRecordingView(audio: audio) {
                guard let session = model.connectedSession, let channel = model.currentChannel else { return }
                audio.startRecording(session: session, generation: model.generation, channel: channel)
            }
        }
        .popover(isPresented: $showingThreshold) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent {
                    Text("\(Int(audio.threshold)) dBFS").monospacedDigit()
                } label: {
                    Text("Activation threshold").layoutPriority(1)
                }
                Slider(value: Binding(get: { audio.threshold }, set: audio.setThreshold),
                       in: VoiceAudio.thresholdRange, step: 1)
                    .accessibilityLabel("Activation threshold")
                    .disabled(audio.calibrating)
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    VoiceInputLevel(level: audio.reading.level, threshold: audio.threshold)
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
            }
            .padding()
            .frame(width: 280)
            .presentationCompactAdaptation(.popover)
        }
        .onChange(of: showingThreshold) { _, showing in if !showing { audio.cancelCalibration() } }
    }

    private func releaseAccessibleTalk() {
        guard accessibleHolding else { return }
        accessibleHolding = false
        audio.press(false)
    }

    private var horizontalInset: CGFloat {
        #if os(iOS)
        compact ? 8 : 12
        #else
        12
        #endif
    }

    @ViewBuilder private var availabilityStatus: some View {
        if let message = audio.message {
            Text(verbatim: message).font(.caption).lineLimit(1)
                .foregroundStyle(audio.standardInput ? Color.secondary : Color.red)
        } else if let reason {
            Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var channelStatus: some View {
        Button(action: revealChannel) {
            Label(model.currentRoom?.name ?? model.server, systemImage: "person.wave.2")
                .font(.headline).lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Show current channel")
    }

    #if os(macOS)
    private var shortcutStatus: LocalizedStringKey {
        let shortcut = hotKey.shortcut.label
        if !audio.globalShortcut { return "\(shortcut) off" }
        if !audio.microphone { return "\(shortcut) paused · microphone off" }
        if audio.shortcutUnavailable || reason != nil { return "\(shortcut) unavailable" }
        return "\(shortcut) ready"
    }
    #endif

    private var fullControls: some View {
        HStack {
            channelStatus
            audioControls.fixedSize(horizontal: true, vertical: false)
            availabilityStatus.layoutPriority(-1)
            Spacer(minLength: 4)
            whisperControl
            talk
        }
    }

    #if os(iOS)
    private var expandsMobileTalk: Bool { audio.captureMode == .pushToTalk }

    private var compactControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            CompactVoiceControlsLayout(expandsTalk: expandsMobileTalk) {
                HStack(spacing: 0) {
                    if compact {
                        channelRevealButton
                    } else {
                        channelStatus.frame(maxWidth: 160)
                    }
                    audioControls
                }
                HStack(spacing: 4) {
                    whisperControl.fixedSize(horizontal: true, vertical: false)
                    talk
                }
                ViewThatFits(in: .horizontal) {
                    availabilityStatus.fixedSize(horizontal: true, vertical: false)
                    Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                }
            }
            if expandsMobileTalk && audio.message != nil {
                availabilityStatus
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
            ConnectionAudioActions(audio: audio, reconnecting: model.reconnecting)
            settings
        }
        .labelStyle(.iconOnly)
    }

    private var settings: some View {
        Menu {
            VoiceMenu(audio: audio, includesMuteControls: false) { showingThreshold = true }
            #if os(macOS)
            Button("Voice playback volume", systemImage: "speaker.wave.2") { audioPopover = .playbackVolume }
            Button("Push-to-talk shortcut…", systemImage: "keyboard") { audioPopover = .talkShortcut }
            Button("Whisper shortcut…", systemImage: "ear") { audioPopover = .whisperShortcut }
            #endif
            Divider()
            Button("Call recording", systemImage: "record.circle") { showingRecording = true }
            Button("Voice diagnostics") { showingDiagnostics = true }
        } label: {
            VoiceControlIcon(title: Text(audio.recordingActive ? "Recording" : "Audio"),
                             symbol: audio.recordingActive ? "record.circle.fill" : "slider.horizontal.3",
                             color: audio.recordingActive ? .red : .primary)
        }
        .labelStyle(.iconOnly)
        .menuOrder(.fixed)
        .fixedSize()
        .disabled(audio.voice == nil || model.reconnecting)
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(Text(audio.recordingActive ? "Recording" : "Audio"))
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
                talkLabel(armed ? "Stop transmitting" : compactTalkStatus ?? "Start transmitting")
                    .foregroundStyle(unavailable ? Color.secondary : Color.white)
                    .background(armed ? AnyShapeStyle(.red) :
                        unavailable ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.accentColor), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(unavailable)
        } else if audio.voiceActivated {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let transmitting = reason == nil && audio.whisperControl == nil && audio.reading.active && audio.voice?.isLocallySpeaking() == true
                talkLabel(transmitting ? "Talking…" : compactTalkStatus ?? "Voice activation")
            }
        } else {
            let available = reason == nil && audio.whisperControl == nil
            #if os(iOS)
            let idleTalkLabel = compactTalkStatus ?? reason ?? "Hold to Talk"
            #else
            let idleTalkLabel = compactTalkStatus ?? "Hold to Talk"
            #endif
            TimelineView(.animation(minimumInterval: 0.15, paused: !audio.channelTalking)) { _ in
                let transmitting = audio.channelTalking && audio.voice?.isLocallySpeaking() == true
                talkLabel(accessibleHolding ? "Stop transmitting" : transmitting ? "Talking…" :
                          audio.channelTalking ? "Ready to speak" : idleTalkLabel, expanding: true)
                    .foregroundStyle(available ? Color.white : Color.secondary)
                    .background(transmitting ? AnyShapeStyle(.green) : available ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Capsule())
            }
                .contentShape(Capsule())
                .overlay {
                    if audio.channelTalking { Capsule().strokeBorder(.primary.opacity(0.4), lineWidth: 2) }
                }
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($holding) { _, pressed, _ in pressed = true })
                .onChange(of: holding) { _, pressed in audio.press((pressed || accessibleHolding) && available) }
                .accessibilityRepresentation {
                    Button(accessibleHolding ? "Stop transmitting" : "Hold to Talk") {
                        guard available else { return }
                        accessibleHolding.toggle()
                        audio.press(accessibleHolding || holding)
                    }
                    .accessibilityHint(reason ?? (accessibleHolding ? "Stop transmitting" : "Activate to start transmitting"))
                    .disabled(!available)
                }
                #if os(macOS)
                .help(Text(shortcutStatus))
                #endif
                .disabled(!available)
        }
    }

    @ViewBuilder private func talkLabel(_ title: LocalizedStringKey, expanding: Bool = false) -> some View {
        let label = Text(title)
            .font(.callout.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 8)
        #if os(iOS)
        if expanding {
            label.frame(minWidth: 84, idealWidth: 112, maxWidth: .infinity, minHeight: 48, maxHeight: 48)
        } else {
            label.frame(width: 112, height: 44)
        }
        #else
        label.frame(width: 112, height: 32)
        #endif
    }
}

#if os(iOS)
// Keep both groups intact if the optional whisper control makes the compact row too wide.
private struct CompactVoiceControlsLayout: Layout {
    let expandsTalk: Bool
    private let spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[1].sizeThatFits(.unspecified)
        let trailingMinimum = minimumTrailingWidth(subviews[1], ideal: trailing.width)
        let width = max(proposal.width ?? (leading.width + spacing + trailing.width), leading.width, trailingMinimum)
        let fitsOneRow = width >= leading.width + spacing + trailingMinimum
        let height = fitsOneRow ? max(leading.height, trailing.height) : leading.height + spacing + trailing.height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let leading = subviews[0].sizeThatFits(.unspecified)
        let trailing = subviews[1].sizeThatFits(.unspecified)
        let trailingMinimum = minimumTrailingWidth(subviews[1], ideal: trailing.width)
        let fitsOneRow = bounds.width >= leading.width + spacing + trailingMinimum
        let trailingWidth = expandsTalk
            ? (fitsOneRow ? bounds.width - leading.width - spacing : bounds.width)
            : trailing.width
        subviews[0].place(at: CGPoint(x: bounds.minX, y: fitsOneRow ? bounds.midY : bounds.minY + leading.height / 2),
                          anchor: .leading, proposal: ProposedViewSize(leading))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: fitsOneRow ? bounds.midY : bounds.maxY - trailing.height / 2),
                          anchor: .trailing, proposal: ProposedViewSize(width: trailingWidth, height: trailing.height))
        let statusWidth = max(0, bounds.width - leading.width - trailingWidth - 2 * spacing)
        subviews[2].place(at: CGPoint(x: bounds.minX + leading.width + spacing, y: bounds.midY),
                          anchor: .leading, proposal: ProposedViewSize(width: statusWidth, height: leading.height))
    }

    private func minimumTrailingWidth(_ trailing: LayoutSubview, ideal: CGFloat) -> CGFloat {
        guard expandsTalk else { return ideal }
        return trailing.sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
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
