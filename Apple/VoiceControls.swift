import SwiftUI

struct VoiceMenu: View {
    @ObservedObject var audio: VoiceAudio
    var showActivationThreshold: (() -> Void)?
    #if os(macOS)
    @ObservedObject private var hotKey = TalkHotKey.shared
    var showTalkShortcut: (() -> Void)?
    #endif

    var body: some View {
        Picker("Transmission mode", selection: Binding(get: { audio.captureMode }, set: audio.setCaptureMode)) {
            ForEach(VoiceCaptureMode.allCases, id: \.self) { mode in
                Label(mode.label, systemImage: mode.systemImage).tag(mode)
            }
        }
        .pickerStyle(.inline)
        #if os(macOS)
        if audio.captureMode == .pushToTalk {
            Divider()
            if let showTalkShortcut {
                Button("Push-to-talk shortcut: \(hotKey.shortcut.label)", systemImage: "chevron.forward",
                       action: showTalkShortcut)
            } else {
                Toggle("Global push to talk (\(hotKey.shortcut.label))", isOn: $audio.globalShortcut)
            }
        }
        #endif
        if audio.voiceActivated, let showActivationThreshold {
            #if os(macOS)
            Divider()
            #endif
            Button("Activation threshold · \(Int(audio.threshold)) dBFS", systemImage: "slider.horizontal.below.rectangle",
                   action: showActivationThreshold)
        }
        #if os(iOS)
        Divider()
        if audio.canToggleSpeaker {
            Button(audio.speakerOverride ? "Use Default Audio Route" : "Use iPhone Loudspeaker",
                   systemImage: audio.speakerOverride ? "speaker.wave.2.fill" : "speaker.wave.2",
                   action: audio.toggleSpeaker)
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
    var paused = false

    var body: some View {
        Image(systemName: symbol)
            #if os(iOS)
            .font(.system(size: 18, weight: .medium))
            .frame(width: 44, height: 44)
            #else
            .font(.system(size: 14, weight: .medium))
            .frame(width: 28, height: 30)
            #endif
            .overlay {
                if paused {
                    Image(systemName: "pause.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.primary, Color.secondary.opacity(0.25))
                        .font(.system(size: 11, weight: .bold))
                        .background(.background, in: Circle())
                        .offset(x: 7, y: 6)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(color)
            .contentShape(Rectangle())
            .accessibilityLabel(title)
    }
}

struct AppAudioMuteActions: View {
    @ObservedObject var audio: VoiceAudio
    @ObservedObject private var mute = AppAudioMute.shared
    @State private var explainsPause = false

    var body: some View {
        let microphone = mute.state.allowsMicrophone && MicrophoneCapture.isAuthorized
        let output = mute.state.allowsOutput
        let paused = microphone && mute.state.pausedByOutput
        #if os(iOS)
        let micIcon = microphone ? "mic.fill" : "mic.slash.fill"
        let outputIcon = output ? "speaker.wave.2.fill" : "speaker.slash.fill"
        #else
        let micIcon = microphone ? "mic" : "mic.slash"
        let outputIcon = output ? "speaker.wave.2" : "speaker.slash"
        #endif
        action(microphone ? "Mute OpenTS Microphone" : "Unmute OpenTS Microphone", icon: micIcon,
               enabled: microphone && !paused, paused: paused) {
            #if os(iOS)
            if paused {
                explainsPause = true
                return
            }
            #endif
            Task { await audio.setAppMicrophoneEnabled(!microphone) }
        }
        #if os(iOS)
        .confirmationDialog("Output off · voice paused", isPresented: $explainsPause, titleVisibility: .visible) {
            Button("Mute OpenTS Microphone") {
                Task { await audio.setAppMicrophoneEnabled(false) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: paused) { if !paused { explainsPause = false } }
        #endif
        action(output ? "Mute OpenTS Output" : "Unmute OpenTS Output", icon: outputIcon, enabled: output) {
            mute.setOutputMuted(output)
        }
    }

    private func action(_ title: LocalizedStringKey, icon: String, enabled: Bool, paused: Bool = false,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VoiceControlIcon(title: Text(title), symbol: icon,
                             color: enabled ? .accentColor : .secondary, paused: paused)
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #else
        .buttonStyle(.borderless)
        .help(paused ? Text("Output off · voice paused") : Text(title))
        #endif
        .accessibilityValue(paused ? Text("Output off · voice paused") : Text(verbatim: ""))
        .accessibilityHint("Applies to all OpenTS connections on this device")
    }
}

// Keep the current view hierarchy and control state when its periodic updates pause.
struct DisplayRefreshSchedule: TimelineSchedule {
    let interval: TimeInterval
    let paused: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> some Sequence<Date> {
        PeriodicTimelineSchedule(from: startDate, by: interval)
            .entries(from: startDate, mode: mode)
            .prefix(paused ? 1 : Int.max)
    }
}

struct VoiceControls: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var audio: VoiceAudio
    let compact: Bool
    let revealRoom: () -> Void
    var shown = true
    let requestTalkPower: (() -> Void)?
    let requestPending: Bool
    let changingRequest: Bool
    @Environment(\.scenePhase) private var phase
    @State private var showingDiagnostics = false
    @State private var showingThreshold = false
    @State private var showingRecording = false
    @State private var showingAudioSettings = false
    #if os(macOS)
    @State private var showingTalkShortcut = false
    @ObservedObject private var hotKey = TalkHotKey.shared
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
        if model.joining { return "Switching room…" }
        guard let room = model.currentRoom else { return "No current room" }
        if !room.audioSupported { return short ? "Unsupported codec" : "Audio unavailable for this codec" }
        if !room.localMemberHasTalkPower { return "Talk power required" }
        if audio.voice == nil { return "Audio unavailable" }
        if audio.manuallyAway { return "Away Status: Cannot Talk" }
        if !audio.microphone && !audio.output { return "Microphone and output muted" }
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
        .onChange(of: shown) { _, visible in
            if !visible && audio.captureMode == .pushToTalk {
                accessibleHolding = false
                audio.press(false)
            }
        }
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
        .onChange(of: audio.roomTalking) { _, talking in if !talking { releaseAccessibleTalk() } }
        .onChange(of: audio.captureMode) { _, _ in accessibleHolding = false }
        .onChange(of: reason != nil) { _, unavailable in if unavailable { releaseAccessibleTalk() } }
        .onChange(of: model.currentRoomID) { _, _ in releaseAccessibleTalk() }
        .sheet(isPresented: $showingDiagnostics) { VoiceDiagnosticsView(audio: audio) }
        .sheet(isPresented: $showingAudioSettings) {
            MicrophoneTestView(settingsAudio: audio, showsAudioSettings: true)
        }
        .sheet(isPresented: $showingRecording) {
            VoiceRecordingView(audio: audio) {
                guard let session = model.connectedSession, let room = model.currentRoomID else { return }
                audio.startRecording(session: session, generation: model.generation, room: room)
            }
        }
        .popover(isPresented: $showingThreshold) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent {
                    Text("\(Int(audio.threshold)) dBFS").monospacedDigit()
                } label: {
                    Text("Activation threshold").layoutPriority(1)
                }
                Group {
                    #if os(macOS)
                    Slider(value: Binding(get: { audio.threshold }, set: { audio.setThreshold($0.rounded()) }),
                           in: VoiceAudio.thresholdRange)
                    #else
                    Slider(value: Binding(get: { audio.threshold }, set: audio.setThreshold),
                           in: VoiceAudio.thresholdRange, step: 1)
                    #endif
                }
                .accessibilityLabel("Activation threshold")
                .disabled(audio.calibrating)
                TimelineView(DisplayRefreshSchedule(interval: 0.1, paused: !shown || phase == .background)) { _ in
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
        if model.reconnecting {
            EmptyView()
        } else if let message = audio.message {
            Text(verbatim: message).font(.caption).lineLimit(1)
                .foregroundStyle(audio.standardInput ? Color.secondary : Color.red)
        } else if let reason {
            Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var currentRoomName: String { model.currentRoom?.name ?? model.server }

    private var showsAwayOnRoom: Bool {
        audio.manuallyAway || (model.connectedSession != nil && model.confirmedSelfMember?.awayMessage != nil)
    }

    private var currentRoomIcon: String { showsAwayOnRoom ? "moon.fill" : "person.wave.2" }

    private var currentRoomAccessibilityLabel: Text {
        if showsAwayOnRoom { Text("\(currentRoomName), Away") }
        else { Text(verbatim: currentRoomName) }
    }

    private var roomStatus: some View {
        Button(action: revealRoom) {
            Label {
                Text(verbatim: currentRoomName)
            } icon: {
                Image(systemName: currentRoomIcon)
            }
            .font(.headline)
            .lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(currentRoomAccessibilityLabel)
        .accessibilityHint("Show current room")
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
            #if os(macOS)
            audioControls.fixedSize()
            Divider().frame(height: 18)
            roomStatus.frame(maxWidth: compact ? 110 : 260, alignment: .leading)
                .help(Text(verbatim: currentRoomName))
            #else
            roomStatus
            audioControls.fixedSize(horizontal: true, vertical: false)
            #endif
            availabilityStatus.layoutPriority(-1)
            Spacer(minLength: 4)
            talk
            #if os(macOS)
            if !compact, let member = model.confirmedSelfMember, let voice = audio.voice {
                Divider().frame(height: 18)
                MemberConnectionQuality(member: member, voice: voice)
            }
            #endif
        }
    }

    #if os(iOS)
    private var expandsMobileTalk: Bool { audio.captureMode == .pushToTalk }

    private var compactControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            CompactVoiceControlsLayout(expandsTalk: expandsMobileTalk) {
                HStack(spacing: 0) {
                    if compact {
                        roomRevealButton
                    } else {
                        roomStatus.frame(maxWidth: 160)
                    }
                    audioControls
                }
                talk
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

    private var roomRevealButton: some View {
        Button(action: revealRoom) {
            VoiceControlIcon(title: currentRoomAccessibilityLabel, symbol: currentRoomIcon)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(currentRoomAccessibilityLabel)
        .accessibilityHint("Show current room")
    }
    #endif

    private var audioControls: some View {
        HStack(spacing: 0) {
            AppAudioMuteActions(audio: audio)
            settings
        }
        .labelStyle(.iconOnly)
    }

    private var settings: some View {
        Menu {
            #if os(macOS)
            VoiceMenu(audio: audio,
                      showActivationThreshold: { showingThreshold = true },
                      showTalkShortcut: { showingTalkShortcut = true })
            #else
            VoiceMenu(audio: audio) { showingThreshold = true }
            #endif
            Button("Audio Settings", systemImage: "slider.horizontal.3") { showingAudioSettings = true }
            Divider()
            Button("Call recording", systemImage: "record.circle") { showingRecording = true }
            Button("Voice diagnostics", systemImage: "waveform.path.ecg") { showingDiagnostics = true }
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
        .popover(isPresented: $showingTalkShortcut) {
            TalkShortcutControl(globalEnabled: $audio.globalShortcut)
        }
        #endif
    }

    @ViewBuilder private var talk: some View {
        if model.reconnecting {
            talkLabel("Reconnecting…")
                .foregroundStyle(.secondary)
                .accessibilityHint("Reconnecting · talk unavailable")
        } else if let requestTalkPower, model.currentRoom?.audioSupported == true,
           model.currentRoom?.localMemberHasTalkPower == false, !audio.continuousArmed {
            Button(action: requestTalkPower) {
                talkLabel(requestPending ? "Cancel request" : "Request to speak", expanding: compact)
                    .foregroundStyle(.tint)
                    .background(.tint.opacity(0.12), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(requestPending ? "Cancel Talk Power Request" : "Request Talk Power")
            .accessibilityValue(requestPending ? Text("Talk Power Requested") : Text("Talk power required"))
            .disabled(changingRequest || model.joining || model.reconnecting)
        } else if audio.captureMode == .continuous {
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
            let paused = !shown || phase == .background || reason != nil || audio.activeTalkGroup != nil
            TimelineView(DisplayRefreshSchedule(interval: 0.1, paused: paused)) { _ in
                let transmitting = reason == nil && audio.activeTalkGroup == nil && audio.reading.active && audio.voice?.isLocallySpeaking() == true
                talkLabel(transmitting ? "Talking…" : compactTalkStatus ?? "Voice activation")
            }
        } else {
            let available = reason == nil && audio.activeTalkGroup == nil
            #if os(iOS)
            let idleTalkLabel = compactTalkStatus ?? reason ?? "Hold to Talk"
            #else
            let idleTalkLabel = compactTalkStatus ?? "Hold to Talk"
            #endif
            TimelineView(.animation(minimumInterval: 0.15, paused: !shown || phase == .background || !audio.roomTalking)) { _ in
                let transmitting = audio.roomTalking && audio.voice?.isLocallySpeaking() == true
                talkLabel(accessibleHolding ? "Stop transmitting" : transmitting ? "Talking…" :
                          audio.roomTalking ? "Ready to speak" : idleTalkLabel, expanding: true)
                    .foregroundStyle(available ? Color.white : Color.secondary)
                    .background(transmitting ? AnyShapeStyle(.green) : available ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Capsule())
            }
                .contentShape(Capsule())
                .overlay {
                    if audio.roomTalking { Capsule().strokeBorder(.primary.opacity(0.4), lineWidth: 2) }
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
