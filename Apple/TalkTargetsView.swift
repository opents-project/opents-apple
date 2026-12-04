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

    func snapshot(for destination: TalkGroup.Destination,
                  memberNames: [String: String] = [:], channelNames: [UInt64: String] = [:],
                  serverMembers: [UInt64: Set<String>] = [:], channelMembers: [UInt64: Set<String>] = [:]) -> TalkTargetSnapshot {
        let rooms = channels.map { id, name in
            TalkTargetSnapshot.Target(name: channelNames[id] ?? name, channel: id)
        }
        let people = members.map { uid, name in
            TalkTargetSnapshot.Target(name: memberNames[uid] ?? name, clients: [uid])
        }
        func group(_ name: String, clients: Set<String>) -> TalkTargetSnapshot.Target {
            let names = Dictionary(uniqueKeysWithValues: clients.map { ($0, memberNames[$0] ?? $0) })
            return TalkTargetSnapshot.Target(name: name, clients: clients, groupMemberNames: names)
        }
        let groups = serverGroups.map { group($0.value, clients: serverMembers[$0.key] ?? []) }
            + channelGroups.map { group($0.value, clients: channelMembers[$0.key] ?? []) }
        return TalkTargetSnapshot(address: destination.address, serverName: destination.serverName,
                                  targets: (rooms + people + groups).sorted { $0.name < $1.name })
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

    func resolve(_ destination: TalkGroup.Destination) -> (wire: WhisperTargets, snapshot: TalkTargetSnapshot)? {
        let selection = TalkTargetSelection(destination)
        let rooms = selection.channels.keys.filter { channels[$0] != nil }
        var recipients = Set(selection.members.keys.filter { members[$0] != nil })
        for id in selection.serverGroups.keys { recipients.formUnion(serverMembers[id] ?? []) }
        for id in selection.channelGroups.keys { recipients.formUnion(channelMembers[id] ?? []) }
        let count = rooms.count + recipients.count
        guard count > 0, count <= TalkTargetSelection.maximumCount else { return nil }
        let snapshot = selection.snapshot(for: destination, memberNames: members, channelNames: channels,
                                          serverMembers: serverMembers, channelMembers: channelMembers)
        return (.init(channels: rooms.sorted(), clientUids: recipients.sorted()), snapshot)
    }
}

struct TalkTargetRoute: Identifiable {
    let id: TalkGroup.Address
    let model: ServerModel
    let serverName: String
}

struct TalkTargetsView: View {
    let routes: [TalkTargetRoute]
    @Binding var destinations: [TalkGroup.Destination]
    @State private var draft: [TalkGroup.Destination]
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    init(routes: [TalkTargetRoute], destinations: Binding<[TalkGroup.Destination]>) {
        self.routes = routes
        _destinations = destinations
        _draft = State(initialValue: destinations.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(routes) { route in
                    TalkRouteChoices(address: route.id, model: route.model, selection: selection(for: route),
                                     heading: routes.count > 1 ? heading(for: route) : nil, search: search)
                }
                if routes.isEmpty {
                    Text("Connect to a server to add targets.").foregroundStyle(.secondary)
                }
                if search.isEmpty && draft.contains(where: { entry in routes.contains { $0.id == entry.address } }) {
                    Section {
                        Button("Clear selection") {
                            let visibleRoutes = Set(routes.map(\.id))
                            draft.removeAll { visibleRoutes.contains($0.address) }
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "Find a target")
            .navigationTitle("Add Targets")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        destinations = draft
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 400)
        #endif
    }

    private func heading(for route: TalkTargetRoute) -> String {
        let sameName = routes.filter { $0.serverName == route.serverName }
        guard sameName.count > 1 else { return route.serverName }
        let nickname = route.model.nickname
        let sameNickname = sameName.filter { $0.model.nickname == nickname }
        let title = route.serverName + " · " + nickname
        if sameNickname.count > 1, let index = sameNickname.firstIndex(where: { $0.id == route.id }) {
            return title + " · " + String(index + 1)
        }
        return title
    }

    private func selection(for route: TalkTargetRoute) -> Binding<TalkTargetSelection> {
        Binding {
            TalkTargetSelection(draft.first { $0.address == route.id })
        } set: { selected in
            let entry = TalkGroup.Destination(address: route.id, serverName: route.serverName,
                                              members: selected.members, channels: selected.channels,
                                              serverGroups: selected.serverGroups, channelGroups: selected.channelGroups)
            if let index = draft.firstIndex(where: { $0.address == route.id }) {
                if entry.hasTargets { draft[index] = entry }
                else { draft.remove(at: index) }
            } else if entry.hasTargets {
                draft.append(entry)
            }
        }
    }
}

private struct TalkRouteChoices: View {
    let address: TalkGroup.Address

    private struct ChoiceID<Key: Hashable>: Hashable {
        let route: TalkGroup.Address
        let kind: WritableKeyPath<TalkTargetSelection, [Key: String]>
        let key: Key
    }

    private struct Choice<Key: Hashable>: Identifiable {
        let id: ChoiceID<Key>
        let name: String
        let available: Bool
    }

    @ObservedObject var model: ServerModel
    @Binding var selection: TalkTargetSelection
    let heading: String?
    let search: String
    @State private var serverDirectory: [UInt64: String] = [:]
    @State private var channelDirectory: [UInt64: String] = [:]

    var body: some View {
        let visible = AvailableTalkTargets(model.channels)
        let members = matches(\.members, visible.members)
        let channels = matches(\.channels, visible.channels)
        let serverGroups = matches(\.serverGroups, serverDirectory.merging(visible.serverGroups) { _, latest in latest })
        let channelGroups = matches(\.channelGroups, channelDirectory.merging(visible.channelGroups) { _, latest in latest })
        Section {
            choices("Members", members)
            choices("TS Channels", channels)
            choices("Server groups", serverGroups)
            choices("Channel groups", channelGroups)
        } header: {
            if let heading, !members.isEmpty || !channels.isEmpty || !serverGroups.isEmpty || !channelGroups.isEmpty {
                Text(verbatim: heading).textCase(nil)
            }
        }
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
    }

    private func matches<Key: Hashable>(_ kind: WritableKeyPath<TalkTargetSelection, [Key: String]>,
                                        _ available: [Key: String]) -> [Choice<Key>] {
        let items = selection[keyPath: kind].merging(available) { _, current in current }
        let matchesRoute = heading?.localizedStandardContains(search) == true
        return items.compactMap { key, name in
            guard search.isEmpty || matchesRoute || name.localizedStandardContains(search) else { return nil }
            return Choice(id: ChoiceID(route: address, kind: kind, key: key), name: name, available: available[key] != nil)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @ViewBuilder private func choices<Key: Hashable>(_ title: LocalizedStringKey, _ matches: [Choice<Key>]) -> some View {
        if !matches.isEmpty {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(matches) { item in
                let kind = item.id.kind
                let key = item.id.key
                let isSelected = selection[keyPath: kind][key] != nil
                Button {
                    if selection[keyPath: kind].removeValue(forKey: key) == nil {
                        selection[keyPath: kind][key] = item.name
                    }
                } label: {
                    HStack {
                        Text(verbatim: item.name)
                        Spacer()
                        if !item.available {
                            Text("Unavailable").font(.caption).foregroundStyle(.secondary)
                        }
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .disabled(!isSelected && (!item.available || selection.count >= TalkTargetSelection.maximumCount))
            }
        }
    }
}
