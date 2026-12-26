import SwiftUI
#if os(macOS)
import AppKit
#endif

enum SidebarSelection: Hashable {
    case room(UInt64)
    case member(MemberSelection)
}

struct MemberSelection: Hashable, Identifiable {
    let clientID: UInt16
    let databaseID: UInt64
    let generation: UInt64
    var id: Self { self }

    init(_ member: RoomMember, generation: UInt64) {
        clientID = member.clientId
        databaseID = member.databaseId
        self.generation = generation
    }

    func matches(_ member: RoomMember) -> Bool {
        member.clientId == clientID && member.databaseId == databaseID
    }

    func find(in nodes: [RoomNode]) -> (member: RoomMember, room: Room)? {
        for node in nodes {
            if let member = node.room.memberDetails.first(where: matches) { return (member, node.room) }
            if let children = node.children, let match = find(in: children) { return match }
        }
        return nil
    }
}

struct MemberDragScope {
    #if os(macOS)
    let targets: MemberDragTargets
    let move: @MainActor (MemberSelection, UInt64, UInt64) -> Void
    #endif
}

#if os(macOS)
private struct SidebarMemberHoverKey: EnvironmentKey {
    static let defaultValue: (@MainActor (MemberSelection) -> Void)? = nil
}

extension EnvironmentValues {
    var sidebarMemberHover: (@MainActor (MemberSelection) -> Void)? {
        get { self[SidebarMemberHoverKey.self] }
        set { self[SidebarMemberHoverKey.self] = newValue }
    }
}

@MainActor
final class MemberDragTargets {
    fileprivate let rows = NSHashTable<MemberDropSurface.Surface>.weakObjects()

    fileprivate func destination(at point: NSPoint, in window: NSWindow, excluding source: UInt64) -> MemberDropSurface.Surface? {
        rows.allObjects.first { row in
            row.room != source && row.window === window && !row.isHiddenOrHasHiddenAncestor
                && row.visibleRect.contains(row.convert(point, from: nil))
        }
    }
}

private struct MemberDragSurface: NSViewRepresentable {
    let member: MemberSelection
    let room: UInt64
    let scope: MemberDragScope
    let select: () -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.interaction = self
    }

    final class Surface: NSView {
        private struct Press {
            let point: NSPoint
            let interaction: MemberDragSurface
            var didDrag = false
        }

        var interaction: MemberDragSurface?
        private var press: Press?
        private weak var highlighted: MemberDropSurface.Surface?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if let interaction {
                press = Press(point: event.locationInWindow, interaction: interaction)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, var press, isDrag(event, press: press) else { return }
            press.didDrag = true
            self.press = press
            let target = destination(for: event, press: press, in: window)
            if highlighted !== target {
                highlighted?.highlight(false)
                target?.highlight(true)
                highlighted = target
            }
            NSCursor.closedHand.set()
        }

        override func mouseUp(with event: NSEvent) {
            guard let press else { return }
            clearPress()
            guard let window, window.isKeyWindow else { return }
            if isDrag(event, press: press) {
                // The release point is authoritative even if AppKit coalesced drag events.
                guard let target = destination(for: event, press: press, in: window) else { return }
                let interaction = press.interaction
                interaction.scope.move(interaction.member, interaction.room, target.room)
            } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
                press.interaction.select()
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window, press != nil { clearPress() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func clearPress() {
            press = nil
            if let highlighted { highlighted.highlight(false) }
            highlighted = nil
            NSCursor.arrow.set()
        }

        private func isDrag(_ event: NSEvent, press: Press) -> Bool {
            let point = event.locationInWindow
            return press.didDrag || hypot(point.x - press.point.x, point.y - press.point.y) >= 4
        }

        private func destination(for event: NSEvent, press: Press, in window: NSWindow) -> MemberDropSurface.Surface? {
            let interaction = press.interaction
            return interaction.scope.targets.destination(at: event.locationInWindow, in: window, excluding: interaction.room)
        }
    }
}

private struct MemberDropSurface: NSViewRepresentable {
    let room: UInt64
    let targets: MemberDragTargets

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.wantsLayer = true
        view.layer?.cornerRadius = 5
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.room = room
        if view.targets !== targets {
            view.targets?.rows.remove(view)
            view.targets = targets
            targets.rows.add(view)
        }
    }

    final class Surface: NSView {
        var room: UInt64 = 0
        weak var targets: MemberDragTargets?

        // Leave ordinary clicks and context menus with the room row.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func highlight(_ active: Bool) {
            layer?.backgroundColor = active ? NSColor.controlAccentColor.withAlphaComponent(0.2).cgColor : nil
        }
    }
}
#endif

struct MemberRoomDrop: ViewModifier {
    let scope: MemberDragScope?
    let room: UInt64

    func body(content: Content) -> some View {
        #if os(macOS)
        if let scope {
            content.overlay {
                MemberDropSurface(room: room, targets: scope.targets)
                    .accessibilityHidden(true)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

struct MemberPlaybackList: View {
    let members: [RoomMember]
    @ObservedObject var audio: VoiceAudio
    @ObservedObject private var contacts = LocalContacts.shared
    let generation: UInt64
    @Binding var selection: SidebarSelection?
    let room: UInt64
    let memberDragScope: MemberDragScope?

    var body: some View {
        ForEach(members.filter(\.isSelf) + members.filter { !$0.isSelf }, id: \.clientId) { member in
            let target = MemberSelection(member, generation: generation)
            let contact = member.isSelf ? nil : member.uid.flatMap { contacts.entries[$0]?.kind }
            MemberRow(member: member, audio: audio, contact: contact, selection: target,
                      room: room, dragScope: memberDragScope) {
                selection = .member(target)
            }
            .tag(SidebarSelection.member(target))
        }
    }
}

private struct MemberRow: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var isEnabled
    let member: RoomMember
    @ObservedObject var audio: VoiceAudio
    let contact: LocalContactKind?
    let selection: MemberSelection
    let room: UInt64
    let dragScope: MemberDragScope?
    let select: () -> Void
    #if os(macOS)
    @Environment(\.sidebarMemberHover) private var sidebarMemberHover
    #endif

    private var voice: Voice? { audio.voice }
    private var isSpeaking: Bool {
        guard contact != .blocked, let voice else { return false }
        if member.isSelf { return voice.isLocallySpeaking() }
        return voice.memberIsSpeaking(clientId: member.clientId, databaseId: member.databaseId)
    }

    private var nameAndStatus: some View {
        let mix = member.isSelf || member.databaseId == 0 ? nil : voice?.speakerMix(databaseId: member.databaseId)
        let muted = mix?.muted == true
        let outputOff = member.isSelf ? !audio.outputEnabledForTab : member.outputMuted || !member.outputEnabled
        let microphoneOff = member.isSelf ? !audio.microphoneEnabledForTab : member.microphoneMuted || !member.microphoneEnabled
        let awayMessage = member.awayMessage
        let awayReason = awayMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasStatus = awayMessage != nil || outputOff || microphoneOff
        let speaking = !hasStatus && !muted && isSpeaking
        let icon: String
        let label: LocalizedStringKey?
        if awayMessage != nil {
            icon = "moon.fill"
            label = "Away"
        } else if outputOff {
            icon = "speaker.slash.fill"
            if member.isSelf {
                label = microphoneOff ? "Microphone and output muted" : "Output off · voice paused"
            } else {
                label = "Output off"
            }
        } else if microphoneOff {
            icon = "mic.slash.fill"
            label = "Microphone off"
        } else if speaking {
            icon = "waveform.circle.fill"
            label = "Speaking"
        } else {
            icon = "person.crop.circle"
            label = nil
        }
        let statusIcon = Image(systemName: icon)
            .font(.system(size: 14, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(speaking ? Color.green : Color.secondary)
            .frame(width: RoomTreeRowLayout.iconWidth, height: RoomTreeRowLayout.iconWidth)
            .accessibilityLabel(Text(label ?? ""))
            .accessibilityHidden(label == nil)
        return HStack(spacing: RoomTreeRowLayout.iconSpacing) {
            Group {
                if let awayReason, !awayReason.isEmpty {
                    statusIcon
                        .help(Text(verbatim: awayReason))
                        .accessibilityValue(Text(verbatim: awayReason))
                } else {
                    statusIcon
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !muted, contact != .blocked, let gain = mix?.gain, gain != 1 {
                    let volume = Text("Member Volume") + Text(verbatim: " ") +
                        Text(Double(gain), format: .percent.precision(.fractionLength(0)))
                    Image(systemName: gain > 1 ? "plus.circle.fill" : "minus.circle.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                        .background(.background, in: Circle())
                        .offset(x: 3, y: 3)
                        .accessibilityLabel(volume)
                        .help(volume)
                }
            }
            Text(verbatim: member.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            if member.iconId != 0 { ServerArtworkImage(source: .customIcon(member.iconId), size: 12) }
            if member.isRecording {
                Image(systemName: "record.circle.fill")
                    .font(.caption2).foregroundStyle(.red)
                    .accessibilityLabel("Recording")
            }
            if let awayReason, !awayReason.isEmpty {
                Text(verbatim: "[\(awayReason)]")
                    .foregroundStyle(.secondary)
                    .truncationMode(.tail)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            trailingStatus(mutedLocally: muted)
        }
        .lineLimit(1)
    }

    private func trailingStatus(mutedLocally: Bool) -> some View {
        let serverGroups = member.serverGroups.filter { $0.iconId != 0 }
        return HStack(spacing: 3) {
            if let contact {
                let label: LocalizedStringKey = contact == .blocked ? "Blocked locally" : "Friend"
                let symbol = contact == .blocked ? "person.crop.circle.badge.xmark" : "person.crop.circle.badge.checkmark"
                Label(label, systemImage: symbol)
                    .labelStyle(.iconOnly)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if mutedLocally {
                Label("Muted locally", systemImage: "speaker.slash")
                    .labelStyle(.iconOnly)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if member.isSelf {
                Text("You").font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
            }
            if !serverGroups.isEmpty {
                MemberGroupBadge(groups: serverGroups, scope: "Server groups", letter: "S", color: .blue)
            }
            if let roomGroup = member.roomGroup, roomGroup.iconId != 0 {
                MemberGroupBadge(groups: [roomGroup], scope: "Room group", letter: "C", color: .purple)
            }
            if let request = member.talkPowerRequest {
                Label("Talk Power Requested", systemImage: "hand.raised.fill")
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help(request.isEmpty ? Text("Talk Power Requested") : Text(verbatim: request))
                    .accessibilityValue(Text(verbatim: request))
            } else if member.talkPowerGranted {
                Label("Talk Power Granted", systemImage: "mic.badge.plus")
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help("Talk Power Granted")
            }
            if member.prioritySpeaker {
                Label("Priority Speaker", systemImage: "megaphone.fill")
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help("Priority Speaker")
            }
        }
        .fixedSize()
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) {
                TimelineView(DisplayRefreshSchedule(interval: 0.25, paused: !isEnabled || phase == .background || voice == nil)) { _ in
                    nameAndStatus.frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .overlay {
                if let dragScope, selection.databaseID != 0, !member.isSelf {
                    MemberDragSurface(member: selection, room: room, scope: dragScope, select: select)
                        .accessibilityHidden(true)
                }
            }
            #endif
            MemberConnectionQuality(member: member, voice: voice)
        }
        .frame(minHeight: 24)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { hovering in
            // Opening a native context menu can move hover away from the row.
            if hovering { sidebarMemberHover?(selection) }
        }
        #endif
    }
}

private struct MemberGroupBadge: View {
    let groups: [ListedGroup]
    let scope: LocalizedStringKey
    let letter: String
    let color: Color

    var body: some View {
        let names = Text(verbatim: groups.map(\.name).joined(separator: ", "))
        HStack(spacing: 2) {
            Text(verbatim: letter)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
                .frame(width: 15, height: 15)
                .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
            ForEach(groups.filter { $0.badgeSource != nil }.prefix(3), id: \.id) { group in
                ServerArtworkImage(source: group.badgeSource, size: 12)
            }
        }
        .help(Text(scope) + Text(verbatim: " · ") + names)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(scope))
        .accessibilityValue(names)
    }
}

struct MemberVolumeRow: View {
    let member: RoomMember
    let voice: Voice
    let model: ServerModel
    let editingDetails: Bool
    let openSettings: () -> Void
    @State private var mix = SpeakerMix(gain: 1, pan: 0, muted: false)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    volumeLabel
                    resetVolume
                }
                VStack(alignment: .leading) {
                    volumeLabel
                    resetVolume
                }
            }
            #if os(iOS)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    muteButton
                    gainSlider.frame(minWidth: 120)
                    settingsButton
                }
                VStack(spacing: 4) {
                    gainSlider
                    HStack {
                        muteButton
                        Spacer()
                        settingsButton
                    }
                }
            }
            #else
            HStack(spacing: 10) {
                muteButton
                gainSlider
                settingsButton
            }
            #endif
        }
        .padding(.vertical, 3)
        .onChange(of: editingDetails, initial: true) {
            mix = voice.speakerMix(databaseId: member.databaseId)
        }
    }

    private var volumeLabel: some View {
        HStack {
            Text("Member Volume")
            Spacer()
            Text(Double(mix.gain), format: .percent.precision(.fractionLength(0)))
                .foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private var resetVolume: some View {
        let target = Text(1.0, format: .percent)
        let label = Text("Member Volume") + Text(verbatim: " ") + target
        return Button {
            binding(\.gain).wrappedValue = 1
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.counterclockwise")
                target
            }
            #if os(iOS)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            #endif
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .help(label)
        .disabled(mix.gain == 1)
    }

    private var muteButton: some View {
        Toggle(isOn: binding(\.muted)) {
            Label("Mute locally", systemImage: mix.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                #if os(iOS)
                .frame(minWidth: 28, minHeight: 28)
                #endif
        }
        .toggleStyle(.button).labelStyle(.iconOnly).help("Mute locally")
        #if os(iOS)
        .controlSize(.regular).hoverEffect(.highlight)
        #endif
    }

    private var gainSlider: some View {
        Slider(value: binding(\.gain), in: 0...2)
            .labelsHidden()
            .accessibilityLabel("Member Volume")
            .accessibilityValue(Double(mix.gain).formatted(.percent))
    }

    private var settingsButton: some View {
        Button(action: openSettings) {
            Label("Playback settings", systemImage: "slider.horizontal.3")
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        .labelStyle(.iconOnly).help("Playback settings")
        #if os(iOS)
        .buttonStyle(.borderless).hoverEffect(.highlight)
        #endif
    }

    private func binding<T>(_ path: WritableKeyPath<SpeakerMix, T>) -> Binding<T> {
        Binding(get: { mix[keyPath: path] }, set: { value in
            var next = voice.speakerMix(databaseId: member.databaseId)
            next[keyPath: path] = value
            next.gain = (next.gain * 20).rounded() / 20
            guard next != mix else { return }
            model.setMemberMix(next, for: member, voice: voice)
            mix = next
        })
    }
}

struct MemberPlaybackSettings: View {
    let member: RoomMember
    let voice: Voice
    let model: ServerModel
    @ObservedObject private var contacts = LocalContacts.shared
    @Environment(\.dismiss) private var dismiss
    @State private var mix = SpeakerMix(gain: 1, pan: 0, muted: false)
    @State private var spatialPosition: SpeakerSpatialPosition?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if contacts.isBlocked(member.uid) {
                        Text("Voice is muted by local blocking.").foregroundStyle(.secondary)
                    }
                    playbackControls
                } header: { Text(verbatim: member.name) }
                Section {
                    Toggle("Spatial audio", isOn: Binding(
                        get: { spatialPosition != nil },
                        set: { enabled in
                            applySpatialPosition(enabled ? SpeakerSpatialPosition(azimuth: 0, elevation: 0, distance: 1) : nil)
                        }
                    ))
                    if let position = spatialPosition { spatialControls(position) }
                } footer: {
                    if spatialPosition != nil {
                        Text("Spatial audio is designed for headphones.").foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Playback settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 275)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .onAppear {
            mix = voice.speakerMix(databaseId: member.databaseId)
            spatialPosition = voice.speakerSpatialPosition(databaseId: member.databaseId)
        }
    }

    private func playbackSlider(value: Binding<Float>, in range: ClosedRange<Float>, step: Float) -> some View {
        #if os(macOS)
        Slider(value: Binding(get: { value.wrappedValue }, set: {
            let rounded = ($0 / step).rounded() * step
            if rounded != value.wrappedValue { value.wrappedValue = rounded }
        }), in: range)
            .labelsHidden()
        #else
        Slider(value: value, in: range, step: step)
        #endif
    }

    private var playbackControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Mute locally", isOn: control(\.muted))
            LabeledContent("Playback volume", value: Double(mix.gain).formatted(.percent))
            playbackSlider(value: control(\.gain), in: 0...2, step: 0.05)
                .accessibilityLabel("Playback volume")
            if spatialPosition == nil {
                LabeledContent("Stereo balance") {
                    if abs(mix.pan) < 0.001 { Text("Center") }
                    else if mix.pan < 0 { Text("Left \(Int((-mix.pan * 100).rounded()))%") }
                    else { Text("Right \(Int((mix.pan * 100).rounded()))%") }
                }
                playbackSlider(value: control(\.pan), in: -1...1, step: 0.05)
                    .accessibilityLabel("Stereo balance")
            }
            Button("Reset playback") {
                apply(SpeakerMix(gain: 1, pan: 0, muted: false))
                applySpatialPosition(nil)
            }
        }
    }

    private func spatialControls(_ position: SpeakerSpatialPosition) -> some View {
        let direction = Int(position.azimuth.rounded())
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Direction") {
                if direction == 0 { Text("Front") }
                else if abs(direction) == 180 { Text("Behind") }
                else if direction < 0 { Text("Left \(-direction)°") }
                else { Text("Right \(direction)°") }
            }
            playbackSlider(value: spatialControl(\.azimuth, value: position.azimuth), in: -180...180, step: 5)
                .accessibilityLabel("Direction")
            LabeledContent("Elevation", value: Measurement(value: Double(position.elevation), unit: UnitAngle.degrees)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided)))
            playbackSlider(value: spatialControl(\.elevation, value: position.elevation), in: -45...45, step: 5)
                .accessibilityLabel("Elevation")
            LabeledContent("Distance", value: Measurement(value: Double(position.distance), unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided)))
            playbackSlider(value: spatialControl(\.distance, value: position.distance), in: 1...8, step: 0.5)
                .accessibilityLabel("Distance")
        }
    }

    private func spatialControl(_ path: WritableKeyPath<SpeakerSpatialPosition, Float>, value: Float) -> Binding<Float> {
        Binding(get: { spatialPosition?[keyPath: path] ?? value }, set: { value in
            guard var updated = spatialPosition else { return }
            updated[keyPath: path] = value
            applySpatialPosition(updated)
        })
    }

    private func applySpatialPosition(_ updated: SpeakerSpatialPosition?) {
        voice.setSpeakerSpatialPosition(databaseId: member.databaseId, position: updated)
        spatialPosition = updated
    }

    private func control<T>(_ path: WritableKeyPath<SpeakerMix, T>) -> Binding<T> {
        Binding(get: { mix[keyPath: path] }, set: { value in
            var updated = voice.speakerMix(databaseId: member.databaseId)
            updated[keyPath: path] = value
            apply(updated)
        })
    }

    private func apply(_ updated: SpeakerMix) {
        model.setMemberMix(updated, for: member, voice: voice)
        mix = updated
    }
}

struct ServerMemberDetails<Actions: View>: View {
    let member: RoomMember
    let room: String
    let inheritedGroupSource: String?
    var avatarControls: AvatarControls? = nil
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        Form {
            Section {
                #if os(macOS)
                HStack(spacing: 12) {
                    ServerArtworkImage(source: avatar, size: 44, fallback: "person.crop.circle")
                        .font(.system(size: 34)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(verbatim: member.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                            if member.isSelf { Text("You").foregroundStyle(.tint) }
                        }
                        Text(verbatim: room).foregroundStyle(.secondary).lineLimit(2)
                    }
                }.padding(.vertical, 5)
                avatarControls
                actions()
                #else
                Label {
                    HStack {
                        Text(verbatim: member.name).font(.title2.weight(.semibold))
                        if member.isSelf { Text("You").font(.caption).foregroundStyle(Color.accentColor) }
                    }
                } icon: {
                    ServerArtworkImage(source: avatar, size: 44,
                                       fallback: "person.crop.circle")
                }
                #endif
            }
            #if os(iOS)
            actions()
            Section { memberFields }
            #else
            Section("Connection Info") { memberFields }
            #endif
            Section("Groups") {
                LabeledContent("Server groups") { groupBadges(member.serverGroups) }
                LabeledContent("Room group") { groupBadges(member.roomGroup.map { [$0] } ?? []) }
                if let inheritedGroupSource {
                    LabeledContent("Inherited from", value: inheritedGroupSource)
                }
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(maxWidth: 720)
        #endif
    }

    @ViewBuilder private var memberFields: some View {
        #if os(iOS)
        LabeledContent("Room", value: room)
        #endif
        if member.isRecording {
            Label("Recording", systemImage: "record.circle.fill").foregroundStyle(.red)
        }
        if member.prioritySpeaker {
            Label("Priority Speaker", systemImage: "megaphone.fill")
        }
        if let away = member.awayMessage {
            LabeledContent("Away") { Text(verbatim: away.isEmpty ? "—" : away) }
        }
        if let request = member.talkPowerRequest {
            LabeledContent("Talk Power Requested") { Text(verbatim: request.isEmpty ? "—" : request) }
        }
        if member.talkPowerGranted {
            Label("Talk Power Granted", systemImage: "mic.badge.plus").foregroundStyle(.secondary)
        }
        let clientVersion = member.opentsVersion.map { "OpenTS \($0)" } ?? member.clientVersion
        if let version = clientVersion, !version.isEmpty {
            LabeledContent("Client version", value: version)
        }
        if let platform = member.clientPlatform, !platform.isEmpty {
            LabeledContent("Platform", value: platform == "OS X" ? "macOS" : platform)
        }
        if let seconds = member.connectedSeconds {
            LabeledContent("Online duration") { MemberOnlineDuration(seconds: seconds) }
        }
        audioStatus("Microphone status", enabled: member.microphoneEnabled, muted: member.microphoneMuted)
        audioStatus("Speakers / headphones", enabled: member.outputEnabled, muted: member.outputMuted)
    }

    private var avatar: ServerImage? {
        guard let uid = member.uid, let revision = member.avatarRevision else { return nil }
        return .avatar(uid: uid, revision: revision)
    }

    @ViewBuilder private func groupBadges(_ groups: [ListedGroup]) -> some View {
        if groups.isEmpty {
            Text(verbatim: "—")
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(groups, id: \.id) { group in
                    HStack {
                        Text(verbatim: group.name)
                        ServerArtworkImage(source: group.badgeSource, fallback: group.builtInBadge)
                    }
                }
            }
        }
    }

    private func audioStatus(_ title: LocalizedStringKey, enabled: Bool, muted: Bool) -> some View {
        LabeledContent(title) {
            if !enabled { Text("Disabled") }
            else if muted { Text("Muted") }
            else { Text("Enabled") }
        }
    }
}

private struct MemberOnlineDuration: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var isEnabled
    let seconds: UInt64
    @State private var receivedAt = ContinuousClock.now

    var body: some View {
        TimelineView(DisplayRefreshSchedule(interval: 1, paused: !isEnabled || phase == .background)) { _ in
            let duration = Duration.seconds(seconds) + receivedAt.duration(to: .now)
            Text(duration, format: .units(allowed: [.days, .hours, .minutes, .seconds]))
                .monospacedDigit()
        }
        .onChange(of: seconds) { _, _ in receivedAt = .now }
    }
}

struct MemberConnectionQuality: View {
    let member: RoomMember
    let voice: Voice?

    var body: some View {
        MemberQualityButton(member: member, voice: voice)
            .id(voice.map(ObjectIdentifier.init))
            .id(member.clientId)
            .id(member.databaseId)
            .id(member.uid)
    }
}

private struct MemberQualityButton: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var isEnabled
    let member: RoomMember
    let voice: Voice?
    @State private var monitor = QualityMonitor()
    @State private var showingDetails = false

    private func lossSummary(_ quality: ConnectionQuality?) -> String {
        if let incoming = percent(quality?.incomingLoss) {
            return String(format: NSLocalizedString("Loss %@", comment: "Compact packet loss summary"), incoming)
        }
        if let outgoing = percent(quality?.outgoingLoss) {
            return String(format: NSLocalizedString("Up loss %@", comment: "Outgoing loss summary"), outgoing)
        }
        return "—"
    }

    private func accessibilityRates(_ quality: ConnectionQuality?) -> String {
        [
            quality?.incomingBytesPerSecond.map { "↓ " + ConnectionUnits.rate($0) },
            quality?.outgoingBytesPerSecond.map { "↑ " + ConnectionUnits.rate($0) },
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }

    var body: some View {
        TimelineView(DisplayRefreshSchedule(interval: 1, paused: !isEnabled || phase == .background || voice == nil)) { tick in
            let quality = member.connectionQuality(using: voice)
            Button { showingDetails = true } label: {
                #if os(macOS)
                let lineSpacing: CGFloat = 0
                #else
                let lineSpacing: CGFloat = 1
                #endif
                ZStack(alignment: .trailing) {
                    Text(verbatim: "\(9_999.formatted()) ms").hidden().accessibilityHidden(true)
                    VStack(alignment: .trailing, spacing: lineSpacing) {
                        Text(verbatim: ping(quality, includeVariation: false))
                        if let loss = treePacketLoss(quality) {
                            Text(verbatim: loss)
                                #if os(macOS)
                                // Fit both metrics within the 24-point member row.
                                .font(.system(size: 9))
                                #endif
                        }
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onChange(of: tick.date, initial: true) { _, date in
                if phase != .background && isEnabled { monitor.observe(quality, at: date) }
            }
            .accessibilityLabel(Text("Connection quality for \(member.name)"))
            .help("Show connection trends and network diagnostics")
            .accessibilityValue(Text(verbatim: [ping(quality), lossSummary(quality), accessibilityRates(quality)].filter { !$0.isEmpty }.joined(separator: ", ")))
        }
        .popover(isPresented: $showingDetails, attachmentAnchor: .point(.trailing)) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Connection quality for \(member.name)").font(.headline)
                    LabeledContent("Connection owner", value: member.isSelf ? String(localized: "This client") : member.name)
                    Divider()
                    QualityTrends(history: monitor.history)
                    Divider()
                    LabeledContent("Receive rate", value: monitor.quality?.incomingBytesPerSecond.map(ConnectionUnits.rate) ?? "—")
                    LabeledContent("Send rate", value: monitor.quality?.outgoingBytesPerSecond.map(ConnectionUnits.rate) ?? "—")
                }
                .monospacedDigit()
                .padding()
            }
            .frame(minWidth: 260, idealWidth: 326, idealHeight: 468)
            .presentationCompactAdaptation(.popover)
        }
    }
}

private extension RoomMember {
    func connectionQuality(using voice: Voice?) -> ConnectionQuality? {
        guard let voice else { return nil }
        if isSelf { return voice.connectionQuality() }
        return voice.memberConnectionQuality(clientId: clientId, databaseId: databaseId)
    }
}

private func ping(_ quality: ConnectionQuality?, includeVariation: Bool = true) -> String {
    guard let ping = quality?.pingMs else { return "—" }
    let pingText = ping.formatted(.number.precision(.fractionLength(0)))
    if includeVariation, let deviation = quality?.deviationMs {
        let variation = deviation.formatted(.number.precision(.fractionLength(0...1)))
        return "\(pingText) ± \(variation) ms"
    }
    return "\(pingText) ms"
}

private func percent(_ value: Float?) -> String? {
    value?.formatted(.percent.precision(.fractionLength(0...1)))
}

private func treePacketLoss(_ quality: ConnectionQuality?) -> String? {
    let losses = [quality?.incomingLoss, quality?.outgoingLoss].compactMap { $0 }
    guard let highest = losses.filter(\.isFinite).max(), highest > 0.01 else { return nil }
    return highest.formatted(.percent.precision(.fractionLength(0...2)))
}
