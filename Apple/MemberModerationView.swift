import SwiftUI

struct MemberModerationTarget {
    let operation: MemberModeration
    let target: MemberGroupAssignmentTarget
    let name: String

    var title: LocalizedStringKey {
        switch operation {
        case .kickRoom: "Kick from Room"
        case .kickServer: "Kick from Server"
        case .banOneHour: "Ban for One Hour"
        }
    }

    var systemImage: String {
        switch operation {
        case .kickRoom: "rectangle.portrait.and.arrow.right"
        case .kickServer: "person.crop.circle.badge.minus"
        case .banOneHour: "hand.raised"
        }
    }

    var confirmation: Text {
        switch operation {
        case .kickRoom: Text("Kick \(name) to the server’s default room?")
        case .kickServer: Text("Disconnect \(name) from this server?")
        case .banOneHour: Text("Disconnect \(name) and apply a one-hour server ban? The server may also ban their IP address.")
        }
    }
}

struct ServerBanListTarget: Identifiable {
    let id = UUID()
    let session: Session
    let generation: UInt64
}

struct ServerBanListView: View {
    let target: ServerBanListTarget
    var isCurrent: () -> Bool = { true }
    @Environment(\.dismiss) private var dismiss
    @State private var bans: [ServerBan] = []
    @State private var selection: UInt32?
    @State private var confirmation: ServerBan?
    @State private var busy = false
    @State private var error: String?

    private var selectedBan: ServerBan? { bans.first { $0.id == selection } }

    @ViewBuilder private var content: some View {
        #if os(iOS)
        MobileModerationList(title: "Server Bans", emptyTitle: "No Server Bans", symbol: "hand.raised",
                             empty: bans.isEmpty, busy: busy, error: error, refresh: load) {
            ForEach(bans, id: \.id) { ban in
                Section {
                    banRow(ban)
                    Button("Unban", systemImage: "person.badge.plus", role: .destructive) {
                        confirmation = ban
                    }
                }
            }
        }
        #else
        VStack(alignment: .leading, spacing: 12) {
            Text("Server Bans").font(.headline)
            if let error {
                Text(verbatim: error).foregroundStyle(.red)
            }
            if busy && bans.isEmpty {
                ProgressView()
            } else if bans.isEmpty && error == nil {
                ContentUnavailableView("No Server Bans", systemImage: "hand.raised")
            } else {
                List(bans, id: \.id, selection: $selection) { ban in
                    banRow(ban)
                    .tag(ban.id)
                }
            }
            HStack {
                Button("Refresh") { Task { await load() } }
                    .disabled(busy)
                Spacer()
                Button("Unban…") { confirmation = selectedBan }
                    .disabled(busy || selectedBan == nil)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(minWidth: 460, minHeight: 290)
        #endif
    }

    var body: some View {
        content
        .task { await load() }
        .alert("Remove Server Ban?", isPresented: Binding(get: { confirmation != nil }, set: { visible in
            if !visible { confirmation = nil }
        }), presenting: confirmation) { ban in
            Button("Cancel", role: .cancel) { }
            Button("Unban", role: .destructive) {
                confirmation = nil
                Task { await unban(ban) }
            }
        } message: { ban in
            Text("Remove \(banTitle(ban))? This removes the selected rule. Other rules may still prevent a connection.")
        }
    }

    private func banRow(_ ban: ServerBan) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(banTitle(ban))
            Group {
                if !ban.ip.isEmpty { Text("IP pattern: \(ban.ip)") }
                if !ban.name.isEmpty { Text("Name pattern: \(ban.name)") }
                if !ban.uid.isEmpty { Text("Identity: \(ban.uid)") }
            }
            .foregroundStyle(.secondary)
            if !ban.reason.isEmpty {
                Text(verbatim: ban.reason).foregroundStyle(.secondary)
            }
        }
    }

    private func banTitle(_ ban: ServerBan) -> String {
        ban.nickname.isEmpty ? String(localized: "Ban #\(ban.id)") : "\(ban.nickname) · #\(ban.id)"
    }

    @MainActor private func load() async {
        guard !busy, isCurrent() else { return }
        busy = true
        defer { busy = false }
        let result = await target.session.listServerBans(generation: target.generation)
        guard isCurrent() else { return }
        error = result.error
        bans = result.bans
        if selectedBan == nil { selection = nil }
    }

    @MainActor private func unban(_ ban: ServerBan) async {
        guard !busy, isCurrent() else { return }
        busy = true
        let failure = await target.session.removeServerBan(id: ban.id, generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        if let failure {
            error = failure
        } else {
            bans.removeAll { $0.id == ban.id }
            selection = nil
            await load()
        }
    }
}

func memberActionFailure(_ error: String) -> Text {
    if error.hasPrefix("Server denied permission") || error.hasPrefix("PermissionsClientInsufficient") {
        if let number = error.split(whereSeparator: { !$0.isNumber }).first {
            return Text("The server denied this member action (permission ID: \(String(number))).")
        }
        return Text("Permission denied")
    }
    return Text(verbatim: NSLocalizedString(error, comment: "Member action error"))
}

struct MemberDestination: Identifiable, Equatable {
    let id: UInt64
    let path: String

    static func choices(in nodes: [RoomNode], excluding source: UInt64, query: String = "") -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [Self] = []
        func visit(_ nodes: [RoomNode], parent: String) {
            for node in nodes {
                let path = parent.isEmpty ? node.room.name : "\(parent) / \(node.room.name)"
                if node.id != source, term.isEmpty || path.localizedStandardContains(term) {
                    result.append(Self(id: node.id, path: path))
                }
                if let children = node.children { visit(children, parent: path) }
            }
        }
        visit(nodes, parent: "")
        return result
    }
}

struct MemberMoveView: View {
    @ObservedObject var model: ServerModel
    let target: MemberGroupAssignmentTarget
    let isCurrent: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var pending: MemberDestination?
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        let member = target.displayedMember(in: model)?.member
        let choices = MemberDestination.choices(in: model.rooms, excluding: target.room, query: query)
        NavigationStack {
            List {
                if let member {
                    Section {
                        ForEach(choices) { room in
                            Button {
                                pending = room
                            } label: {
                                Label(room.path, systemImage: "bubble.left")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text(verbatim: member.name)
                    }
                }
            }
            .overlay {
                if choices.isEmpty { ContentUnavailableView("No Matching Rooms", systemImage: "magnifyingglass") }
            }
            .searchable(text: $query, prompt: "Search Rooms")
            .navigationTitle("Move to Room")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .disabled(sending)
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 380)
        #endif
        .interactiveDismissDisabled(sending)
        .onChange(of: member?.isSelf != false, initial: true) { _, unavailable in
            if unavailable { dismiss() }
        }
        .alert("Confirm Member Action", isPresented: Binding(get: { pending != nil }, set: {
            if !$0 { pending = nil }
        }), presenting: pending) { destination in
            Button("Cancel", role: .cancel) {}
            Button("Move") { Task { await move(destination) } }
        } message: { destination in
            if let member { Text("Move \(member.name) to “\(destination.path)”?") }
        }
        .alert("Couldn’t Move Member", isPresented: Binding(get: { failure != nil }, set: {
            if !$0 { failure = nil }
        }), presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            memberActionFailure(error)
        }
    }

    @MainActor private func move(_ destination: MemberDestination) async {
        guard !sending, isCurrent(), target.liveMember(in: model)?.isSelf == false else { return }
        guard MemberDestination.choices(in: model.rooms, excluding: target.room).contains(destination) else {
            failure = "Room is unavailable."
            return
        }
        sending = true
        defer { sending = false }
        let error = await model.changeRoom(.moveMember(clientId: target.member.clientID,
                                                       databaseId: target.member.databaseID,
                                                       source: target.room, destination: destination.id),
                                           generation: target.member.generation)
        guard isCurrent() else { return }
        if let error { failure = error } else { dismiss() }
    }
}
