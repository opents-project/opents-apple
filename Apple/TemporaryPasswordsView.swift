import SwiftUI

struct TemporaryPasswordsTarget: Identifiable {
    let session: Session
    let generation: UInt64
    let server: String
    let id = UUID()
}

struct TemporaryPasswordsView: View {
    let target: TemporaryPasswordsTarget
    let channels: [ChannelNode]
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var passwords: [TemporaryServerPassword]?
    @State private var busy = false
    @State private var creating = false
    @State private var revealed: String?
    @State private var pendingRevoke: TemporaryServerPassword?
    @State private var confirmsRevoke = false
    @State private var error: String?
    @State private var status: LocalizedStringKey?
    @State private var password = ""
    @State private var description = ""
    @State private var validityMinutes = "60"
    @State private var channelID: UInt64 = 0
    @State private var channelPassword = ""

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Server", value: target.server)
                if creating {
                    creationFields
                } else {
                    passwordList
                }
                if let status { Label(status, systemImage: "checkmark.circle") }
                if let error { Text(verbatim: error).foregroundStyle(.red) }
                if busy { ProgressView() }
            }
            .formStyle(.grouped)
            .navigationTitle(creating ? "New Temporary Password" : "Temporary Server Passwords")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(creating ? "Cancel" : "Done") {
                        if creating {
                            clearDraft()
                            error = nil
                            creating = false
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
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                            .disabled(busy)
                    }
                }
            }
        }
        .task { await reload() }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Revoke this temporary password?", isPresented: $confirmsRevoke,
                            titleVisibility: .visible, presenting: pendingRevoke) { row in
            Button("Revoke Password", role: .destructive) { Task { await revoke(row) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This password will no longer allow new connections.")
        }
        .onChange(of: confirmsRevoke) { _, presented in
            if !presented { pendingRevoke = nil }
        }
        #if os(macOS)
        .frame(minWidth: 530, minHeight: 390)
        #endif
    }

    private var passwordList: some View {
        Section("Active Passwords") {
            if let passwords {
                if passwords.isEmpty {
                    Text("No active temporary passwords.").foregroundStyle(.secondary)
                }
                ForEach(passwords, id: \.password) { row in
                    VStack(alignment: .leading, spacing: 8) {
                        if row.description.isEmpty {
                            Text("Temporary Password").font(.headline)
                        } else {
                            Text(row.description).font(.headline)
                        }
                        if !row.creator.isEmpty { LabeledContent("Created by", value: row.creator) }
                        LabeledContent("Expires") {
                            Text(Date(timeIntervalSince1970: Double(row.expiresAt)), format: .dateTime)
                        }
                        LabeledContent("Join Channel") { channelLabel(row.channelId) }
                        if revealed == row.password {
                            Text(verbatim: row.password).monospaced().textSelection(.enabled).privacySensitive()
                        }
                        HStack {
                            Button(revealed == row.password ? "Hide Password" : "Show Password") {
                                revealed = revealed == row.password ? nil : row.password
                            }
                            Spacer()
                            Button("Revoke Password", role: .destructive) {
                                pendingRevoke = row
                                confirmsRevoke = true
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                    .disabled(busy)
                }
            }
            Button("New Temporary Password", systemImage: "plus") {
                revealed = nil
                error = nil
                status = nil
                creating = true
            }
            .disabled(busy)
        }
    }

    private var creationFields: some View {
        Section {
            SecureField("Password", text: $password)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            TextField("Description (optional)", text: $description)
            LabeledContent("Validity (minutes)") {
                TextField("", text: $validityMinutes)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel(Text("Validity (minutes)"))
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
            }
            Picker("Join Channel", selection: $channelID) {
                Text("Default channel").tag(UInt64(0))
                ForEach(channelChoices) { channel in
                    Text(channel.path).tag(channel.id)
                }
            }
            if channelID != 0 {
                SecureField("Channel Password (optional)", text: $channelPassword)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }
        }
        .disabled(busy)
        .onChange(of: channelID) { _, _ in channelPassword = "" }
    }

    private struct ChannelChoice: Identifiable {
        let id: UInt64
        let path: String
    }

    private var channelChoices: [ChannelChoice] {
        func choices(_ nodes: [ChannelNode], parents: [String]) -> [ChannelChoice] {
            nodes.flatMap { node in
                let path = parents + [node.room.name]
                return [ChannelChoice(id: node.id, path: path.joined(separator: " / "))]
                    + choices(node.children ?? [], parents: path)
            }
        }
        return choices(channels, parents: [])
    }

    @ViewBuilder private func channelLabel(_ id: UInt64) -> some View {
        if id == 0 {
            Text("Default channel")
        } else if let channel = channelChoices.first(where: { $0.id == id }) {
            Text(channel.path)
        } else {
            Text("#\(id)")
        }
    }

    private var canCreate: Bool {
        !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && durationSeconds != nil
            && (channelID == 0 || channelChoices.contains(where: { $0.id == channelID }))
    }

    private var durationSeconds: UInt32? {
        guard let minutes = UInt32(validityMinutes.trimmingCharacters(in: .whitespaces)),
              minutes > 0, minutes <= UInt32.max / 60 else { return nil }
        return minutes * 60
    }

    private func clearDraft() {
        password = ""
        description = ""
        validityMinutes = "60"
        channelID = 0
        channelPassword = ""
    }

    private func reload() async {
        guard !busy, isCurrent() else { return }
        busy = true
        error = nil
        revealed = nil
        let response = await target.session.listTemporaryServerPasswords(generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        passwords = response.error == nil ? response.passwords : nil
        if let failure = response.error { showError(failure) }
    }

    private func create() async {
        guard !busy, isCurrent(), canCreate, let durationSeconds else { return }
        busy = true
        error = nil
        let failure = await target.session.createTemporaryServerPassword(
            password: password, description: description, durationSeconds: durationSeconds,
            channelId: channelID, channelPassword: channelPassword, generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        if let failure {
            showError(failure)
        } else {
            clearDraft()
            creating = false
            status = "Temporary password created."
            await reload()
        }
    }

    private func revoke(_ row: TemporaryServerPassword) async {
        guard !busy, isCurrent() else { return }
        busy = true
        status = nil
        error = nil
        revealed = nil
        let failure = await target.session.revokeTemporaryServerPassword(password: row.password, generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        if let failure {
            showError(failure)
        } else {
            status = "Temporary password revoked."
            await reload()
        }
    }

    private func showError(_ failure: String) {
        error = NSLocalizedString(failure, comment: "Temporary server password error")
    }
}
