import SwiftUI

struct PrivilegeKeyManagementView: View {
    let target: PrivilegeKeyTarget
    let rooms: [RoomNode]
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
    @State private var roomID: UInt64 = 0
    @State private var description = ""

    private var canCreate: Bool {
        (groups[kind] ?? []).contains { $0.id == groupID }
            && (kind == .server || roomChoices.contains { $0.id == roomID })
    }

    var body: some View {
        ServerManagementContent {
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
                    #if os(iOS)
                    if creating {
                        Button("Cancel") { creating = false; error = nil }.disabled(busy)
                    }
                    #else
                    Button(creating ? "Cancel" : "Done") {
                        if creating {
                            creating = false
                            error = nil
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(busy)
                    #endif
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
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 380)
        #endif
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
                    LabeledContent(key.kind == .server ? "Server group" : "Room group") {
                        Text(verbatim: groupName(key))
                    }
                    if key.kind == .room {
                        LabeledContent("Room") {
                            Text(verbatim: roomChoices.first { $0.id == key.roomId }?.path ?? "#\(key.roomId)")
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
                roomID = 0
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
                Text("Room group").tag(GroupKind.room)
            }
            Picker("Group", selection: $groupID) {
                Text("Select a group").tag(UInt64(0))
                ForEach(groups[kind] ?? [], id: \.id) { group in
                    Text(verbatim: group.name).tag(group.id)
                }
            }
            if kind == .room {
                Picker("Room", selection: $roomID) {
                    Text("Select a room").tag(UInt64(0))
                    ForEach(roomChoices) { room in
                        Text(verbatim: room.path).tag(room.id)
                    }
                }
            }
            TextField("Description (optional)", text: $description)
        }
        .disabled(busy)
        .onChange(of: kind) { _, _ in
            groupID = 0
            roomID = 0
            Task { await loadGroups() }
        }
    }

    private struct RoomChoice: Identifiable {
        let id: UInt64
        let path: String
    }

    private var roomChoices: [RoomChoice] {
        func choices(_ nodes: [RoomNode], parents: [String]) -> [RoomChoice] {
            nodes.flatMap { node in
                let path = parents + [node.room.name]
                let choice = RoomChoice(id: node.id, path: path.joined(separator: " / "))
                return [choice] + choices(node.children ?? [], parents: path)
            }
        }
        return choices(rooms, parents: [])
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
        for kind in [GroupKind.server, .room] where result.keys.contains(where: { $0.kind == kind }) {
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
            kind: kind, groupId: groupID, roomId: kind == .room ? roomID : 0,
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
