import SwiftUI

struct ServerMembersTarget: Identifiable {
    let id = UUID()
    let session: Session
    let generation: UInt64
}

struct ServerMembersView: View {
    @ObservedObject var model: ServerModel
    let target: ServerMembersTarget
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var members: [ServerMemberRecord] = []
    @State private var nextOffset: UInt32?
    @State private var search = ""
    @State private var hideVisibleOnline = false
    @State private var busy = false
    @State private var error: String?
    @State private var permissionTarget: DirectPermissionEditorTarget?

    private var visibleOnlineIDs: Set<UInt64> {
        var ids: Set<UInt64> = []
        func collect(_ nodes: [RoomNode]) {
            for node in nodes {
                ids.formUnion(node.room.memberDetails.map(\.databaseId))
                collect(node.children ?? [])
            }
        }
        collect(model.rooms)
        return ids
    }

    private func visibleMembers(onlineIDs: Set<UInt64>) -> [ServerMemberRecord] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = term.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        return members.filter { member in
            (!hideVisibleOnline || !onlineIDs.contains(member.databaseId))
                && (term.isEmpty || member.name.localizedStandardContains(term) || String(member.databaseId) == id)
        }
    }

    var body: some View {
        let onlineIDs = visibleOnlineIDs
        let results = visibleMembers(onlineIDs: onlineIDs)
        return ServerManagementContent {
            List {
                #if os(iOS)
                Toggle("Offline or Not Visible", isOn: $hideVisibleOnline)
                #endif
                if let error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
                if !busy, error == nil, results.isEmpty {
                    Text(members.isEmpty ? "No members." : "No matching members.").foregroundStyle(.secondary)
                }
                ForEach(results, id: \.databaseId) { member in
                    memberRow(member, online: onlineIDs.contains(member.databaseId))
                }
                if busy {
                    ProgressView().controlSize(.small)
                } else if let offset = nextOffset {
                    Button("Load more members") { Task { await load(offset: offset) } }
                }
            }
            .listStyle(.plain)
            .searchable(text: $search, prompt: Text("Search loaded members"))
            .navigationTitle("Server Members")
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem {
                    Toggle("Offline or Not Visible", isOn: $hideVisibleOnline)
                }
                #endif
                ToolbarItem {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await load(offset: 0) } }
                        .disabled(busy)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 575, minHeight: 390)
        #endif
        .task { await load(offset: 0) }
        .sheet(item: $permissionTarget) { editor in
            DirectPermissionsView(target: editor, isCurrent: isCurrent)
        }
    }

    private func memberRow(_ member: ServerMemberRecord, online: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: member.name)
                HStack(spacing: 8) {
                    Text("#\(member.databaseId)").monospacedDigit()
                    if member.lastConnected > 0 {
                        let date = Date(timeIntervalSince1970: TimeInterval(member.lastConnected))
                        Text("Last connected \(date.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if online {
                Label("Online", systemImage: "circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            Button("Edit Member Permissions", systemImage: "pencil") {
                guard isCurrent() else { return }
                permissionTarget = .init(session: target.session, generation: target.generation,
                                         subject: .client(databaseId: member.databaseId), name: member.name)
            }
            .labelStyle(.iconOnly)
            .help(Text("Edit Member Permissions"))
        }
    }

    private func load(offset: UInt32) async {
        guard !busy, isCurrent(), !Task.isCancelled else { return }
        busy = true
        defer { busy = false }
        error = nil
        let result = await target.session.listServerMembers(offset: offset, generation: target.generation)
        guard isCurrent(), !Task.isCancelled else { return }
        error = result.error
        guard error == nil else { return }
        if offset == 0 {
            members = result.members
        } else {
            let existing = Set(members.map(\.databaseId))
            members.append(contentsOf: result.members.filter { !existing.contains($0.databaseId) })
        }
        nextOffset = result.nextOffset
    }
}
