import SwiftUI

struct TalkTargetSelection {
    static let maximumCount = 32

    var members: [String: String] = [:]
    var channels: [UInt64: String] = [:]

    var count: Int { members.count + channels.count + serverGroups.count + channelGroups.count }

    var serverGroups: [UInt64: String] = [:]
    var channelGroups: [UInt64: String] = [:]

    init(_ destination: TalkGroup.Destination?) {
        members = destination?.members ?? [:]
        channels = destination?.channels ?? [:]
        serverGroups = destination?.serverGroups ?? [:]
        channelGroups = destination?.channelGroups ?? [:]
    }

}

struct AvailableTalkTargets {
    private(set) var members: [String: String] = [:]
    private(set) var channels: [UInt64: String] = [:]

    private(set) var serverGroups: [UInt64: String] = [:]
    private(set) var channelGroups: [UInt64: String] = [:]
    private var serverMembers: [UInt64: Set<String>] = [:]
    private var channelMembers: [UInt64: Set<String>] = [:]

    init(_ nodes: [ChannelNode]) {
        func visit(_ nodes: [ChannelNode], path: [String] = []) {
            for node in nodes {
                let ancestry = path + [node.room.name]
                channels[node.id] = ancestry.joined(separator: " / ")
                for member in node.room.memberDetails where !member.isSelf {
                    if let uid = LocalContact.validUID(member.uid) {
                        members[uid] = member.name
                        for group in member.serverGroups {
                            serverGroups[group.id] = group.name
                            serverMembers[group.id, default: []].insert(uid)
                        }
                        if let group = member.channelGroup {
                            channelGroups[group.id] = group.name
                            channelMembers[group.id, default: []].insert(uid)
                        }
                    }
                }
                visit(node.children ?? [], path: ancestry)
            }
        }
        visit(nodes)
    }

    func resolve(_ selection: TalkTargetSelection) -> (wire: WhisperTargets, names: [String], partial: Bool)? {
        let rooms = selection.channels.keys.filter { channels[$0] != nil }
        let people = selection.members.keys.filter { members[$0] != nil }
        var recipients = Set(people)
        var partial = rooms.count != selection.channels.count || people.count != selection.members.count
        for (groups, membership) in [(selection.serverGroups, serverMembers), (selection.channelGroups, channelMembers)] {
            for id in groups.keys {
                if let online = membership[id], !online.isEmpty { recipients.formUnion(online) }
                else { partial = true }
            }
        }
        let count = rooms.count + recipients.count
        guard count > 0, count <= TalkTargetSelection.maximumCount else { return nil }
        let names = rooms.compactMap { channels[$0] } + recipients.compactMap { members[$0] }
        return (.init(channels: rooms.sorted(), clientUids: recipients.sorted()), names.sorted(), partial)
    }
}

struct TalkTargetsView: View {
    @Binding var selection: TalkTargetSelection
    @ObservedObject var model: ServerModel
    @State private var serverDirectory: [UInt64: String] = [:]
    @State private var channelDirectory: [UInt64: String] = [:]
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        NavigationStack {
            let visible = AvailableTalkTargets(model.channels)
            List {
                Section("Members") { choices($selection.members, visible.members) }
                Section("TS Channels") { choices($selection.channels, visible.channels) }
                Section("Server groups") { choices($selection.serverGroups, serverDirectory.merging(visible.serverGroups) { _, latest in latest }) }
                Section("Channel groups") { choices($selection.channelGroups, channelDirectory.merging(visible.channelGroups) { _, latest in latest }) }
            }
            .searchable(text: $search, prompt: "Find a target")
            .navigationTitle("Targets")
            .task(id: model.generation) {
                serverDirectory = [:]
                channelDirectory = [:]
                guard let session = model.connectedSession else { return }
                let generation = model.generation
                for kind in [GroupKind.server, .channel] {
                    let result = await session.listPermissionDirectoryGroups(kind: kind, generation: generation)
                    guard !Task.isCancelled, model.generation == generation, model.connectedSession === session else { return }
                    guard result.error == nil else { continue }
                    let names = Dictionary(result.groups.map { ($0.id, $0.name) }, uniquingKeysWith: { _, current in current })
                    if kind == .server { serverDirectory = names } else { channelDirectory = names }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear selection") { selection = .init(nil) }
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

    private func choices<Key: Hashable>(_ selected: Binding<[Key: String]>, _ available: [Key: String]) -> some View {
        let items = selected.wrappedValue.merging(available) { _, current in current }
        return ForEach(matching(items), id: \.key) { item in
            targetRow(name: item.value, selected: selected.wrappedValue[item.key] != nil,
                      available: available[item.key] != nil) {
                Self.toggle(item.key, name: item.value, in: &selected.wrappedValue)
            }
        }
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
        .disabled(!selected && (!available || selection.count >= TalkTargetSelection.maximumCount))
    }

    private static func toggle<Key: Hashable>(_ key: Key, name: String, in items: inout [Key: String]) {
        if items.removeValue(forKey: key) == nil {
            items[key] = name
        }
    }
}
