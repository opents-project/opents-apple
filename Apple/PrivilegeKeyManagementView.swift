import SwiftUI

#if os(macOS)
struct PrivilegeKeyManagementView: View {
    let target: PrivilegeKeyTarget
    let channels: [ChannelNode]
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var keys: [ServerPrivilegeKey]?
    @State private var groups: [GroupKind: [ListedGroup]] = [:]
    @State private var busy = false
    @State private var creating = false
    @State private var error: String?
    @State private var status: LocalizedStringKey?
    @State private var revealedKey: String?
    @State private var pendingRevoke: String?
    @State private var createdKey: String?
    @State private var kind: GroupKind = .server
    @State private var groupID: UInt64 = 0
    @State private var channelID: UInt64 = 0
    @State private var description = ""

    private var canCreate: Bool {
        (groups[kind] ?? []).contains { $0.id == groupID }
            && (kind == .server || channelChoices.contains { $0.id == channelID })
    }

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Server", value: target.server)
                if creating {
                    creationFields
                } else {
                    keyList
                }
                if let status { Label(status, systemImage: "checkmark.circle") }
                if let error { Text(verbatim: error).foregroundStyle(.red) }
                if busy { ProgressView() }
            }
            .formStyle(.grouped)
            .navigationTitle(creating ? "New Privilege Key" : "Manage Privilege Keys")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(creating ? "Cancel" : "Done") {
                        if creating {
                            creating = false
                            error = nil
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        Button("Create") { Task { await create() } }
                            .disabled(busy || !canCreate)
                    } else {
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await loadList() } }
                            .disabled(busy)
                    }
                }
            }
        }
        .frame(minWidth: 520, minHeight: 380)
        .task { await loadList() }
        .interactiveDismissDisabled(busy)
        .alert("Revoke This Privilege Key?", isPresented: Binding(
            get: { pendingRevoke != nil },
            set: { if !$0 { pendingRevoke = nil } }
        ), presenting: pendingRevoke) { key in
            Button("Cancel", role: .cancel) {}
            Button("Revoke Key", role: .destructive) { Task { await revoke(key) } }
        } message: { _ in
            Text("This key will no longer grant group membership.")
        }
    }

    private var keyList: some View {
        Section("Unused Privilege Keys") {
            if let createdKey, keys == nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("New Privilege Key").font(.headline)
                    keyRowActions(createdKey)
                }
            }
            if keys?.isEmpty == true && createdKey == nil {
                Text("No unused privilege keys.").foregroundStyle(.secondary)
            }
            ForEach(keys ?? [], id: \.key) { key in
                VStack(alignment: .leading, spacing: 7) {
                    if !key.description.isEmpty { Text(key.description).font(.headline) }
                    LabeledContent(key.kind == .server ? "Server group" : "Channel group") {
                        Text(verbatim: groupName(key))
                    }
                    if key.kind == .channel {
                        LabeledContent("Channel") {
                            Text(verbatim: channelChoices.first { $0.id == key.channelId }?.path ?? "#\(key.channelId)")
                        }
                    }
                    LabeledContent("Created") {
                        Text(Date(timeIntervalSince1970: Double(key.createdAt)), format: .dateTime)
                    }
                    keyRowActions(key.key)
                }
                .disabled(busy)
            }
            Button("New Privilege Key", systemImage: "plus") {
                description = ""
                groupID = 0
                channelID = 0
                status = nil
                revealedKey = nil
                creating = true
                Task { await loadGroups() }
            }
            .disabled(busy)
        }
    }

    private func keyRowActions(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if revealedKey == key {
                Text(verbatim: key).font(.system(.body, design: .monospaced))
                    .textSelection(.enabled).privacySensitive()
            }
            HStack {
                Button(revealedKey == key ? "Hide Privilege Key" : "Show Privilege Key") {
                    revealedKey = revealedKey == key ? nil : key
                }
                Spacer()
                Button("Revoke Key", role: .destructive) { pendingRevoke = key }
            }
            .buttonStyle(.borderless)
        }
    }

    private var creationFields: some View {
        Section {
            Picker("Group type", selection: $kind) {
                Text("Server group").tag(GroupKind.server)
                Text("Channel group").tag(GroupKind.channel)
            }
            Picker("Group", selection: $groupID) {
                Text("Select a group").tag(UInt64(0))
                ForEach(groups[kind] ?? [], id: \.id) { group in
                    Text(verbatim: group.name).tag(group.id)
                }
            }
            if kind == .channel {
                Picker("Channel", selection: $channelID) {
                    Text("Select a channel").tag(UInt64(0))
                    ForEach(channelChoices) { channel in
                        Text(verbatim: channel.path).tag(channel.id)
                    }
                }
            }
            TextField("Description (optional)", text: $description)
        }
        .disabled(busy)
        .onChange(of: kind) { _, _ in
            groupID = 0
            channelID = 0
            Task { await loadGroups() }
        }
    }

    private struct ChannelChoice: Identifiable {
        let id: UInt64
        let path: String
    }

    private var channelChoices: [ChannelChoice] {
        func choices(_ nodes: [ChannelNode], parents: [String]) -> [ChannelChoice] {
            nodes.flatMap { node in
                let path = parents + [node.room.name]
                let choice = ChannelChoice(id: node.id, path: path.joined(separator: " / "))
                return [choice] + choices(node.children ?? [], parents: path)
            }
        }
        return choices(channels, parents: [])
    }

    private func groupName(_ key: ServerPrivilegeKey) -> String {
        groups[key.kind]?.first { $0.id == key.groupId }?.name ?? "#\(key.groupId)"
    }

    private func loadList(keepingCreatedKey: Bool = false) async {
        guard !busy, isCurrent() else { return }
        busy = true
        defer { busy = false }
        revealedKey = nil
        if !keepingCreatedKey { createdKey = nil }
        error = nil
        let result = await target.session.listPrivilegeKeys(generation: target.generation)
        guard isCurrent() else { return }
        keys = result.error == nil ? result.keys : nil
        if let failure = result.error {
            error = NSLocalizedString(failure, comment: "List privilege keys error")
        } else {
            createdKey = nil
        }
        for kind in [GroupKind.server, .channel] where result.keys.contains(where: { $0.kind == kind }) {
            let groupList = await target.session.listAssignableGroups(kind: kind, generation: target.generation)
            guard isCurrent() else { return }
            if groupList.error == nil { groups[kind] = groupList.groups }
        }
    }

    private func loadGroups() async {
        guard !busy, isCurrent() else { return }
        let selectedKind = kind
        busy = true
        defer { busy = false }
        error = nil
        let result = await target.session.listAssignableGroups(kind: selectedKind, generation: target.generation)
        guard isCurrent() else { return }
        groups[selectedKind] = result.error == nil ? result.groups : nil
        if let failure = result.error {
            error = NSLocalizedString(failure, comment: "Load groups for privilege keys error")
        }
    }

    private func create() async {
        guard !busy, isCurrent(), canCreate else { return }
        busy = true
        error = nil
        let result = await target.session.createPrivilegeKey(
            kind: kind, groupId: groupID, channelId: kind == .channel ? channelID : 0,
            description: description, generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        if let key = result.key {
            createdKey = key
            status = "Privilege key created."
            creating = false
            await loadList(keepingCreatedKey: true)
        } else if let failure = result.error {
            error = NSLocalizedString(failure, comment: "Create privilege key error")
        }
    }

    private func revoke(_ key: String) async {
        guard !busy, isCurrent() else { return }
        busy = true
        revealedKey = nil
        error = nil
        status = nil
        let failure = await target.session.revokePrivilegeKey(key: key, generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        if let failure {
            error = NSLocalizedString(failure, comment: "Revoke privilege key error")
        } else {
            status = "Privilege key revoked."
            await loadList()
        }
    }
}
#endif
