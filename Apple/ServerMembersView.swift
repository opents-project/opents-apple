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
            memberList(results, onlineIDs: onlineIDs)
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
        .frame(minWidth: 575, idealWidth: 720, minHeight: 340, idealHeight: 480)
        #endif
        .task { await load(offset: 0) }
        .sheet(item: $permissionTarget) { editor in
            DirectPermissionsView(target: editor, isCurrent: isCurrent)
        }
    }

    @State private var selection = Set<UInt64>()

    @State private var sortOrder: [KeyPathComparator<MemberRow>] = []

    private struct MemberRow: Identifiable {
        var name: String { member.name }
        var timestamp: Int64 { member.lastConnected }
        let online: Int
        let member: ServerMemberRecord
        var id: UInt64 { member.databaseId }
        var lastConnected: Date? {
            member.lastConnected > 0 ? Date(timeIntervalSince1970: TimeInterval(member.lastConnected)) : nil
        }
    }

    private func memberList(_ results: [ServerMemberRecord], onlineIDs: Set<UInt64>) -> some View {
        #if os(macOS)
        memberTable(results, onlineIDs: onlineIDs)
        #else
        AdaptiveManagementResults(minimumWidth: 560) {
            VStack(spacing: 0) {
                Toggle("Offline or Not Visible", isOn: $hideVisibleOnline).padding(10)
                memberTable(results, onlineIDs: onlineIDs)
            }
        } list: {
            compactList(results, onlineIDs: onlineIDs)
        }
        #endif
    }

    private func memberTable(_ results: [ServerMemberRecord], onlineIDs: Set<UInt64>) -> some View {
        var rows = results.map { MemberRow(online: onlineIDs.contains($0.databaseId) ? 1 : 0, member: $0) }
        if !sortOrder.isEmpty { rows.sort(using: sortOrder) }
        return VStack(spacing: 0) {
            if let error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled).padding(8) }
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Member", value: \.name) { row in
                    Text(verbatim: row.member.name).help(Text(verbatim: row.member.name))
                }
                .width(min: 115)
                TableColumn("Client database ID", value: \.id) { row in
                    Text(verbatim: "#\(row.id)").monospacedDigit()
                }
                .width(min: 80, ideal: 130)
                TableColumn("Online", value: \.online) { row in
                    if onlineIDs.contains(row.id) {
                        Label("Online", systemImage: "circle.fill").foregroundStyle(.green)
                    }
                }
                .width(min: 65, ideal: 80)
                TableColumn("Last connected", value: \.timestamp) { row in
                    if let date = row.lastConnected {
                        Text(date.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
                    } else {
                        Text("Date unknown").foregroundStyle(.secondary)
                    }
                }
                .width(min: 110, ideal: 175)
                TableColumn("Permissions") { row in
                    editButton(row.member).buttonStyle(.borderless)
                }
                .width(min: 50, ideal: 90)
            }
            .managementCopy(rows, selection: $selection) { row in
                "#\(row.id)\t\(row.member.name)\t\(row.lastConnected?.ISO8601Format() ?? "")"
            }
            .overlay {
                if !busy, error == nil, results.isEmpty {
                    Text(members.isEmpty ? "No members." : "No matching members.").foregroundStyle(.secondary)
                }
            }
            if busy || nextOffset != nil {
                Divider()
                pagination.padding(8)
            }
        }
    }
    #if os(iOS)
    private func compactList(_ results: [ServerMemberRecord], onlineIDs: Set<UInt64>) -> some View {
        List {
            Toggle("Offline or Not Visible", isOn: $hideVisibleOnline)
            if let error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
            if !busy, error == nil, results.isEmpty {
                Text(members.isEmpty ? "No members." : "No matching members.").foregroundStyle(.secondary)
            }
            ForEach(results, id: \.databaseId) { member in
                memberRow(member, online: onlineIDs.contains(member.databaseId))
            }
            pagination
        }
        .listStyle(.plain)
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
            editButton(member)
        }
    }
    #endif

    @ViewBuilder private var pagination: some View {
        if busy {
            ProgressView().controlSize(.small)
        } else if let offset = nextOffset {
            Button("Load more members") { Task { await load(offset: offset) } }
        }
    }

    private func editButton(_ member: ServerMemberRecord) -> some View {
        Button("Edit Member Permissions", systemImage: "pencil") {
            guard isCurrent() else { return }
            permissionTarget = .init(session: target.session, generation: target.generation,
                                     subject: .client(databaseId: member.databaseId), name: member.name)
        }
        .labelStyle(.iconOnly)
        .help(Text("Edit Member Permissions"))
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
