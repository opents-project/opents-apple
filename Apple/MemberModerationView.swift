import SwiftUI

#if os(macOS)
struct MemberModerationTarget {
    let operation: MemberModeration
    let target: MemberGroupAssignmentTarget
    let name: String

    var title: LocalizedStringKey {
        switch operation {
        case .kickChannel: "Kick from Channel"
        case .kickServer: "Kick from Server"
        case .banOneHour: "Ban for One Hour"
        }
    }

    var confirmation: Text {
        switch operation {
        case .kickChannel: Text("Kick \(name) to the server’s default channel?")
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
    @Environment(\.dismiss) private var dismiss
    @State private var bans: [ServerBan] = []
    @State private var selection: UInt32?
    @State private var confirmation: ServerBan?
    @State private var busy = false
    @State private var error: String?

    private var selectedBan: ServerBan? { bans.first { $0.id == selection } }

    var body: some View {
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

    private func banTitle(_ ban: ServerBan) -> String {
        ban.nickname.isEmpty ? String(localized: "Ban #\(ban.id)") : "\(ban.nickname) · #\(ban.id)"
    }

    @MainActor private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let result = await target.session.listServerBans(generation: target.generation)
        error = result.error
        bans = result.bans
        if selectedBan == nil { selection = nil }
    }

    @MainActor private func unban(_ ban: ServerBan) async {
        guard !busy else { return }
        busy = true
        let failure = await target.session.removeServerBan(id: ban.id, generation: target.generation)
        busy = false
        if let failure {
            error = failure
        } else {
            bans.removeAll { $0.id == ban.id }
            selection = nil
            await load()
        }
    }
}
#endif
