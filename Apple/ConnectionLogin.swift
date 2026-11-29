import SwiftUI

struct ConnectionLogin {
    var serverPassword = ""
    var defaultChannel = ""
    var channelPassword = ""

    var coreOptions: LoginOptions {
        LoginOptions(serverPassword: serverPassword, defaultChannel: defaultChannel,
                     channelPassword: channelPassword)
    }
}

extension ConnectionLogin {
    init(invite: ServerInvite) {
        self.init(serverPassword: invite.serverPassword, defaultChannel: invite.defaultChannel,
                  channelPassword: invite.channelPassword)
    }
}

struct ConnectionLoginFields: View {
    @Binding var login: ConnectionLogin

    var body: some View {
        SecureField("Server password", text: $login.serverPassword)
        TextField("Default channel", text: $login.defaultChannel)
            .autocorrectionDisabled()
        SecureField("Default channel password", text: $login.channelPassword)
            .disabled(login.defaultChannel.isEmpty)
    }
}

struct ConnectionAddressField: View {
    @Binding var address: String
    @Binding var nickname: String
    @Binding var login: ConnectionLogin
    @FocusState private var editingAddress: Bool
    @State private var invalidInvite = false
    @State private var includesPrivilegeKey: Bool

    init(address: Binding<String>, nickname: Binding<String>, login: Binding<ConnectionLogin>,
         includesPrivilegeKey: Bool = false) {
        _address = address
        _nickname = nickname
        _login = login
        _includesPrivilegeKey = State(initialValue: includesPrivilegeKey)
    }

    var body: some View {
        TextField("Address or server nickname", text: Binding(get: { address }, set: editAddress))
            .autocorrectionDisabled()
            .focused($editingAddress)
            .onSubmit {
                if ServerInvite.matches(address) { loadInvite() }
            }
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            #endif
        if ServerInvite.matches(address) {
            Button("Load invite link", systemImage: "link", action: loadInvite)
        }
        if invalidInvite {
            Text("This TeamSpeak invite link is invalid.").foregroundStyle(.red)
        } else if includesPrivilegeKey {
            InvitePrivilegeKeyNotice()
        }
    }

    private func editAddress(_ text: String) {
        guard text != address else { return }
        invalidInvite = false
        includesPrivilegeKey = false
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
        login = ConnectionLogin(invite: invite)
        includesPrivilegeKey = invite.includesPrivilegeKey
        // End the native text edit so it releases the link, which can contain passwords.
        editingAddress = false
    }
}

private struct InvitePrivilegeKeyNotice: View {
    var body: some View {
        Text("Invite privilege keys are unavailable in OpenTS.")
            .foregroundStyle(.secondary)
    }
}
