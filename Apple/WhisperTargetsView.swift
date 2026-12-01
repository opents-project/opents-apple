import SwiftUI

struct WhisperTargetSelection: Codable {
    static let maximumCount = 32

    var members: [String: String] = [:]
    var channels: [UInt64: String] = [:]

    var count: Int { members.count + channels.count }

    static func load(for account: ChatAccount) -> Self {
        let key = "whisperTargets.v1." + account.fileName
        guard let bytes = UserDefaults.standard.data(forKey: key),
              let selection = try? JSONDecoder().decode(Self.self, from: bytes),
              selection.count <= maximumCount else { return Self() }
        return selection
    }

    func save(for account: ChatAccount) {
        let key = "whisperTargets.v1." + account.fileName
        if count == 0 {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let bytes = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(bytes, forKey: key)
        }
    }
}

struct VisibleWhisperTargets {
    let members: [String: String]
    let channels: [UInt64: String]

    init(_ nodes: [ChannelNode]) {
        var members: [String: String] = [:]
        var channels: [UInt64: String] = [:]
        func visit(_ nodes: [ChannelNode], path: [String] = []) {
            for node in nodes {
                let ancestry = path + [node.room.name]
                channels[node.id] = ancestry.joined(separator: " / ")
                for member in node.room.memberDetails where !member.isSelf {
                    if let uid = LocalContact.validUID(member.uid) {
                        members[uid] = member.name
                    }
                }
                visit(node.children ?? [], path: ancestry)
            }
        }
        visit(nodes)
        self.channels = channels
        self.members = members
    }

    func active(_ selection: WhisperTargetSelection) -> WhisperTargets? {
        let roomIDs = selection.channels.keys.filter { channels[$0] != nil }
        let uids = selection.members.keys.filter { members[$0] != nil }
        guard !roomIDs.isEmpty || !uids.isEmpty else { return nil }
        return WhisperTargets(channels: roomIDs.sorted(), clientUids: uids.sorted())
    }
}

struct WhisperTargetsView: View {
    @Binding var selection: WhisperTargetSelection
    let visible: VisibleWhisperTargets
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Members") {
                    let members = selection.members.merging(visible.members) { _, current in current }
                    ForEach(matching(members), id: \.key) { member in
                        targetRow(
                            name: member.value,
                            selected: selection.members[member.key] != nil,
                            available: visible.members[member.key] != nil
                        ) {
                            Self.toggle(member.key, name: member.value, in: &selection.members)
                        }
                    }
                }
                Section("Channels") {
                    let channels = selection.channels.merging(visible.channels) { _, current in current }
                    ForEach(matching(channels), id: \.key) { channel in
                        targetRow(
                            name: channel.value,
                            selected: selection.channels[channel.key] != nil,
                            available: visible.channels[channel.key] != nil
                        ) {
                            Self.toggle(channel.key, name: channel.value, in: &selection.channels)
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "Find a member or channel")
            .navigationTitle("Whisper Targets")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear selection") { selection = .init() }
                        .disabled(selection.count == 0)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 400)
        #endif
    }

    private func matching<Key: Hashable>(_ items: [Key: String]) -> [(key: Key, value: String)] {
        items.filter { search.isEmpty || $0.value.localizedStandardContains(search) }
            .sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }
    }

    private func targetRow(name: String, selected: Bool, available: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(verbatim: name)
                Spacer()
                if !available {
                    Text("Unavailable").font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!selected && (!available || selection.count >= WhisperTargetSelection.maximumCount))
    }

    private static func toggle<Key: Hashable>(_ key: Key, name: String, in items: inout [Key: String]) {
        if items.removeValue(forKey: key) == nil {
            items[key] = name
        }
    }
}

struct WhisperHoldButton: View {
    @ObservedObject var audio: VoiceAudio
    let targets: WhisperTargets?
    let canTalk: Bool
    @Environment(\.scenePhase) private var phase
    @GestureState private var holding = false
    @State private var id = UUID()

    private var control: VoiceAudio.WhisperControl { .button(id) }
    private var armed: Bool { audio.whisperControl == control }
    private var enabled: Bool {
        canTalk && audio.captureMode.allowsWhisper && audio.microphone && audio.output && !audio.calibrating
    }

    var body: some View {
        let transmitting = armed && audio.talking
        Image(systemName: transmitting ? "ear.fill" : "ear")
            .font(.callout.bold())
            .foregroundStyle(transmitting ? Color.white : enabled && targets != nil ? Color.accentColor : Color.secondary)
            .frame(minWidth: 44, minHeight: 44)
            .background(transmitting ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Capsule())
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, pressed, _ in pressed = true })
            .onChange(of: holding) { _, pressed in
                if pressed && enabled { audio.beginWhisper(targets, from: control) }
                else if !pressed { release() }
            }
            .onChange(of: phase) { _, phase in if phase != .active { release() } }
            .onDisappear(perform: release)
            .accessibilityRepresentation {
                Button(armed ? "Stop whispering" : "Hold to Whisper") {
                    if armed { release() }
                    else if enabled, let targets { audio.beginWhisper(targets, from: control) }
                }
                .disabled(!armed && (!enabled || targets == nil))
            }
            .help("Hold to Whisper")
    }

    private func release() {
        audio.endWhisper(from: control)
    }
}
