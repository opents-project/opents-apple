import SwiftUI

struct MemberGroupAssignmentTarget: Identifiable {
    let id = UUID()
    let member: MemberSelection
    let session: Session
    let channel: UInt64

    @MainActor func displayedMember(in model: ServerModel) -> (member: RoomMember, room: Room)? {
        guard model.groupPermissionSession === session, model.groupPermissionGeneration == member.generation,
              let match = member.find(in: model.channels), channel == match.room.id else { return nil }
        return match
    }

    @MainActor func liveMember(in model: ServerModel) -> RoomMember? {
        guard member.databaseID != 0, displayedMember(in: model) != nil else { return nil }
        let snapshot = session.snapshot()
        guard !snapshot.reconnecting, !snapshot.server.isEmpty, snapshot.audioGeneration == member.generation,
              let room = snapshot.rooms.first(where: { $0.id == channel }),
              let match = room.memberDetails.first(where: member.matches) else { return nil }
        return match
    }
}

struct MemberGroupAssignmentView: View {
    @ObservedObject var model: ServerModel
    let target: MemberGroupAssignmentTarget
    var kind: GroupKind = .server
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: GroupPermissionResponse?
    @State private var loading = false
    @State private var saving = false
    @State private var saveError: String?
    @State private var ownGroupChange: Change?
    @State private var awaitingConfirmation: Change?
    @State private var confirmationTimedOut = false

    private struct GroupOption {
        let group: ListedGroup
        let listed: Bool
    }

    private struct Change: Equatable {
        let group: UInt64
        let name: String
        let assigned: Bool

        func isApplied(to member: RoomMember, kind: GroupKind) -> Bool {
            switch kind {
            case .server: member.serverGroups.contains { $0.id == group } == assigned
            case .channel: member.channelGroup?.id == group
            }
        }
    }

    private var displayedMember: (member: RoomMember, room: Room)? { target.displayedMember(in: model) }

    private var confirmationArrived: Bool {
        guard let awaitingConfirmation, let displayedMember else { return false }
        return awaitingConfirmation.isApplied(to: displayedMember.member, kind: kind)
    }

    var body: some View {
        content
        .interactiveDismissDisabled(saving)
        .onChange(of: displayedMember == nil, initial: true) { _, missing in
            if missing { dismiss() }
        }
        .onChange(of: confirmationArrived) { _, arrived in
            if arrived { awaitingConfirmation = nil }
        }
        .alert("Couldn’t Change Group", isPresented: Binding(get: { saveError != nil }, set: { visible in
            if !visible { saveError = nil }
        }), presenting: saveError) { _ in
            Button("OK", role: .cancel) { }
        } message: { error in
            #if os(iOS)
            if error.hasPrefix("PermissionsClientInsufficient") {
                Text("Permission denied")
            } else {
                Text(verbatim: error)
            }
            #else
            Text(verbatim: error)
            #endif
        }
        .alert("Change Your Groups?", isPresented: Binding(get: { ownGroupChange != nil }, set: { visible in
            if !visible { ownGroupChange = nil }
        }), presenting: ownGroupChange) { change in
            Button("Cancel", role: .cancel) { }
            Button("Change Group") {
                ownGroupChange = nil
                Task { await submit(change, confirmed: true) }
            }
        } message: { change in
            if kind == .channel {
                Text("Switch your channel group to \(change.name)? This may change your permissions in this channel.")
            } else if change.assigned {
                Text("Add yourself to \(change.name)? This may change your permissions on this server.")
            } else {
                Text("Remove yourself from \(change.name)? This may change your permissions on this server.")
            }
        }
        .task { await loadGroups() }
        .task(id: awaitingConfirmation) {
            guard let awaitingConfirmation else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard self.awaitingConfirmation == awaitingConfirmation else { return }
            confirmationTimedOut = true
        }
    }

    private var title: LocalizedStringKey { kind == .server ? "Set Server Group" : "Set Channel Group" }

    @ViewBuilder private var content: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            if let displayedMember {
                let options = groupOptions(for: displayedMember.member)
                header(member: displayedMember.member)
                Divider()
                groupList(options, member: displayedMember.member)
                Divider()
                footer
            }
        }
        .frame(width: 440)
        #else
        NavigationStack {
            List {
                if let displayedMember {
                    let options = groupOptions(for: displayedMember.member)
                    Section {
                        groupRows(options, member: displayedMember.member)
                        groupStatus
                        if catalog?.error != nil {
                            Button("Retry") { Task { await loadGroups() } }.disabled(loading)
                        }
                    } header: {
                        Text(verbatim: displayedMember.member.name)
                    }
                    if kind == .channel {
                        Section {
                            LabeledContent("Channel", value: displayedMember.room.name)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { doneButton } }
        }
        #endif
    }

    #if os(macOS)
    private func header(member: RoomMember) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(verbatim: member.name).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private func groupList(_ options: [GroupOption], member: RoomMember) -> some View {
        let rowHeight: CGFloat = 26
        let inset: CGFloat = 6
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if options.isEmpty, let catalog, catalog.error == nil {
                    Text("No assignable groups.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                }
                ForEach(options, id: \.group.id) { option in
                    groupRow(option, for: member)
                        .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, inset)
        }
        .frame(height: min(180, CGFloat(max(3, options.count)) * rowHeight + 2 * inset))
    }

    private var footer: some View {
        let loadError = catalog?.error
        return HStack(spacing: 12) {
            groupStatus.frame(maxWidth: .infinity, alignment: .leading)
            if loadError != nil {
                Button("Retry") { Task { await loadGroups() } }
                    .disabled(loading)
            }
            doneButton.keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
    #endif

    @ViewBuilder private func groupRows(_ options: [GroupOption], member: RoomMember) -> some View {
        if options.isEmpty, let catalog, catalog.error == nil {
            Text("No assignable groups.").foregroundStyle(.secondary)
        }
        ForEach(options, id: \.group.id) { option in groupRow(option, for: member) }
    }

    private var doneButton: some View {
        Button("Done") { dismiss() }.disabled(saving)
    }

    private var groupStatus: some View {
        Group {
            if let error = catalog?.error {
                failure(error)
            } else if saving || loading {
                ProgressView().controlSize(.small)
            } else if awaitingConfirmation != nil {
                if confirmationTimedOut {
                    Text("The server accepted the change. The membership update is still pending.")
                } else {
                    Text("Waiting for the server to confirm group membership…")
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func failure(_ description: String) -> some View {
        if description.hasPrefix("PermissionsClientInsufficient") {
            Label("Permission denied", systemImage: "lock")
                .foregroundStyle(.red)
                .help(description)
        } else {
            Text(verbatim: description).foregroundStyle(.red).help(description)
        }
    }

    private func groupOptions(for member: RoomMember) -> [GroupOption] {
        let available = catalog?.error == nil ? catalog?.groups ?? [] : []
        let availableIDs = Set(available.map(\.id))
        let options = available.map { GroupOption(group: $0, listed: true) }
        let assigned = kind == .server ? member.serverGroups : member.channelGroup.map { [$0] } ?? []
        let readOnly = assigned.filter { !availableIDs.contains($0.id) }.map { GroupOption(group: $0, listed: false) }
        return (options + readOnly).sorted { $0.group.id < $1.group.id }
    }

    @ViewBuilder private func groupRow(_ option: GroupOption, for member: RoomMember) -> some View {
        let group = option.group
        let canChange = option.listed && !saving && !loading && awaitingConfirmation == nil
        if kind == .channel {
            let selected = member.channelGroup?.id == group.id
            Button {
                Task { await submit(Change(group: group.id, name: group.name, assigned: true)) }
            } label: {
                HStack {
                    Text(verbatim: group.name)
                    Spacer()
                    if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                }
            }
            .disabled(!canChange || selected)
            .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            let assigned = member.serverGroups.contains { $0.id == group.id }
            Toggle(isOn: Binding(get: { assigned }, set: { included in
                Task { await submit(Change(group: group.id, name: group.name, assigned: included)) }
            })) {
                Text(verbatim: group.name)
            }
            #if os(macOS)
            .toggleStyle(.checkbox)
            #endif
            .disabled(!canChange)
        }
    }

    @MainActor private func loadGroups() async {
        guard !Task.isCancelled, !loading, !saving, awaitingConfirmation == nil else { return }
        guard target.liveMember(in: model) != nil else { dismiss(); return }
        loading = true
        defer { loading = false }
        catalog = nil
        let groups = await target.session.memberGroupAssignmentOptions(
            kind: kind, clientId: target.member.clientID, databaseId: target.member.databaseID,
            channel: target.channel, generation: target.member.generation
        )
        let response = GroupPermissionResponse(groups: groups, permissions: [], definitions: [],
                                               defaultGroup: nil, members: [],
                                               error: groups.isEmpty ? String(localized: "Permission denied") : nil)
        guard !Task.isCancelled else { return }
        guard target.liveMember(in: model) != nil else { dismiss(); return }
        catalog = response
    }

    @MainActor private func submit(_ change: Change, confirmed: Bool = false) async {
        guard !saving, !loading, awaitingConfirmation == nil, ownGroupChange == nil,
              let catalog, catalog.error == nil,
              catalog.groups.contains(where: { $0.id == change.group }) else { return }
        guard let member = target.liveMember(in: model) else { dismiss(); return }
        guard !change.isApplied(to: member, kind: kind) else { return }
        if member.isSelf, !confirmed {
            ownGroupChange = change
            return
        }
        saving = true
        saveError = nil
        confirmationTimedOut = false
        let selection = target.member
        let groups = await target.session.memberGroupAssignmentOptions(
            kind: kind, clientId: selection.clientID, databaseId: selection.databaseID,
            channel: target.channel, generation: selection.generation
        )
        guard target.liveMember(in: model) != nil else { saving = false; dismiss(); return }
        guard groups.contains(where: { $0.id == change.group }) else {
            saving = false
            saveError = String(localized: "Permission denied")
            return
        }
        let response: GroupPermissionResponse
        if kind == .channel {
            response = await target.session.setMemberChannelGroup(group: change.group, clientId: selection.clientID,
                                                                 databaseId: selection.databaseID, channel: target.channel,
                                                                 generation: selection.generation)
        } else {
            response = await target.session.setMemberServerGroup(group: change.group, clientId: selection.clientID,
                                                                databaseId: selection.databaseID, member: change.assigned,
                                                                generation: selection.generation)
        }
        saving = false
        guard target.liveMember(in: model) != nil else { dismiss(); return }
        saveError = response.error
        if response.error == nil, let displayedMember, !change.isApplied(to: displayedMember.member, kind: kind) {
            awaitingConfirmation = change
        }
    }
}
