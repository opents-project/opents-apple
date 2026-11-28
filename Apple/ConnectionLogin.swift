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
    @Binding var login: ConnectionLogin

    var body: some View {
        TextField("Address or server nickname", text: Binding(
            get: { address },
            set: { value in
                if value.trimmingCharacters(in: .whitespacesAndNewlines) !=
                    address.trimmingCharacters(in: .whitespacesAndNewlines) {
                    login = ConnectionLogin()
                }
                address = value
            }
        ))
        .autocorrectionDisabled()
        #if os(iOS)
        .textInputAutocapitalization(.never)
        .keyboardType(.URL)
        #endif
    }
}
