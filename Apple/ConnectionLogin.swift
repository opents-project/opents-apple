import SwiftUI

struct ConnectionLogin: Equatable {
    var serverPassword: String
    var defaultRoom: String
    var roomPassword: String
    private(set) var invitePrivilegeKey: InvitePrivilegeKey?

    struct InvitePrivilegeKey: Equatable {
        let address: String
        let value: String
    }

    init(serverPassword: String = "", defaultRoom: String = "", roomPassword: String = "") {
        self.serverPassword = serverPassword
        self.defaultRoom = defaultRoom
        self.roomPassword = roomPassword
    }

    var coreOptions: LoginOptions {
        LoginOptions(serverPassword: serverPassword, defaultRoom: defaultRoom,
                     roomPassword: roomPassword)
    }

    mutating func takeInvitePrivilegeKey(for address: String) -> String? {
        defer { invitePrivilegeKey = nil }
        guard invitePrivilegeKey?.address == address else { return nil }
        return invitePrivilegeKey?.value
    }

    var withoutInvitePrivilegeKey: Self {
        var copy = self
        copy.invitePrivilegeKey = nil
        return copy
    }
}

extension ConnectionLogin {
    init(invite: ServerInvite, usesPrivilegeKey: Bool = true) {
        self.init(serverPassword: invite.serverPassword, defaultRoom: invite.defaultRoom,
                  roomPassword: invite.roomPassword)
        if usesPrivilegeKey, let key = invite.privilegeKey {
            invitePrivilegeKey = InvitePrivilegeKey(address: invite.address, value: key)
        }
    }
}

struct ConnectionLoginFields: View {
    @Binding var login: ConnectionLogin

    var body: some View {
        SecureField("Server password", text: $login.serverPassword)
        TextField("Default room", text: $login.defaultRoom)
            .autocorrectionDisabled()
        SecureField("Default room password", text: $login.roomPassword)
            .disabled(login.defaultRoom.isEmpty)
    }
}

struct ConnectionAddressField: View {
    @Binding var address: String
    @Binding var nickname: String
    @Binding var login: ConnectionLogin
    private let title: LocalizedStringKey
    private let label: LocalizedStringKey?
    private let focusesEmptyAddress: Bool
    @FocusState private var editingAddress: Bool
    @State private var didFocusAddress = false
    @State private var invalidInvite = false
    var usesPrivilegeKey = true
    @State private var skippedBookmarkPrivilegeKey = false

    init(address: Binding<String>, nickname: Binding<String>, login: Binding<ConnectionLogin>,
         usesPrivilegeKey: Bool = true, title: LocalizedStringKey = "Address or server nickname",
         label: LocalizedStringKey? = nil, focusesEmptyAddress: Bool = false) {
        _address = address
        _nickname = nickname
        _login = login
        self.usesPrivilegeKey = usesPrivilegeKey
        self.title = title
        self.label = label
        self.focusesEmptyAddress = focusesEmptyAddress
    }

    var body: some View {
        if let label {
            LabeledContent(label) {
                addressInput.labelsHidden().multilineTextAlignment(.trailing)
            }
        } else {
            addressInput
        }
        if ServerInvite.matches(address) {
            Button("Load invite link", systemImage: "link", action: loadInvite)
        }
        if invalidInvite {
            Text("This TeamSpeak invite link is invalid.").foregroundStyle(.red)
        } else if login.invitePrivilegeKey != nil && usesPrivilegeKey {
            Label("This invite’s privilege key will be used after connecting.", systemImage: "key")
                .foregroundStyle(.secondary)
        } else if skippedBookmarkPrivilegeKey {
            Text("Invite privilege keys aren’t saved in bookmarks.").foregroundStyle(.secondary)
        }
    }

    private var addressInput: some View {
        TextField(label ?? title, text: Binding(get: { address }, set: editAddress),
                  prompt: label.map { _ in Text(title) })
            .autocorrectionDisabled()
            .focused($editingAddress)
            .onAppear {
                guard focusesEmptyAddress, !didFocusAddress else { return }
                didFocusAddress = true
                if address.isEmpty { editingAddress = true }
            }
            .onSubmit {
                if ServerInvite.matches(address) { loadInvite() }
            }
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            #endif
    }

    private func editAddress(_ text: String) {
        guard text != address else { return }
        invalidInvite = false
        skippedBookmarkPrivilegeKey = false
        // A complete address pasted over ordinary text can be loaded immediately. Keep an
        // invite being typed in place until the user finishes and chooses Load invite link.
        if !ServerInvite.matches(address), ServerInvite.matches(text), let invite = ServerInvite(text) {
            apply(invite)
            return
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines) !=
            address.trimmingCharacters(in: .whitespacesAndNewlines) {
            login = ConnectionLogin()
        }
        address = text
    }

    private func loadInvite() {
        guard let invite = ServerInvite(address) else {
            invalidInvite = true
            return
        }
        apply(invite)
    }

    private func apply(_ invite: ServerInvite) {
        address = invite.address
        if let nickname = invite.nickname { self.nickname = nickname }
        login = ConnectionLogin(invite: invite, usesPrivilegeKey: usesPrivilegeKey)
        skippedBookmarkPrivilegeKey = !usesPrivilegeKey && invite.privilegeKey != nil
        // End the native text edit so it releases the link, which can contain passwords.
        editingAddress = false
    }
}
