import Foundation

@main
enum BookmarkConnectionCheck {
    @MainActor static func main() throws {
        let legacy = Data("""
            [{"id":"7FD677A4-D271-4DE1-B0A9-081BC0341B41","name":"Old","address":"localhost","nickname":"Tester"}]
            """.utf8)
        let bookmarks = ServerBookmark.saved(from: legacy)
        precondition(bookmarks.count == 1 && bookmarks[0].identity == nil)
        precondition(bookmarks[0].connectionIdentity(fallingBackTo: "current") == "current")
        let legacyLogin = try bookmarks[0].login()
        precondition(legacyLogin.serverPassword.isEmpty && legacyLogin.defaultRoom.isEmpty &&
                     legacyLogin.roomPassword.isEmpty)

        var bookmark = bookmarks[0]
        bookmark.identity = .init(uid: nil)
        bookmark.defaultRoom = "Parent/Child Room"
        bookmark.hasPasswords = true
        let explicitDefault = ServerBookmark.saved(from: try JSONEncoder().encode([bookmark]))[0]
        precondition(explicitDefault.identity != nil && explicitDefault.identity?.uid == nil)

        precondition(explicitDefault.connectionIdentity(fallingBackTo: "current") == nil)

        bookmark.identity = .init(uid: "synthetic-imported-uid")
        precondition(bookmark.connectionIdentity(fallingBackTo: "current") == "synthetic-imported-uid")
        let metadata = try JSONEncoder().encode([bookmark])
        precondition(ServerBookmark.saved(from: metadata) == [bookmark])
        let document = try JSONSerialization.jsonObject(with: metadata) as! [[String: Any]]
        precondition(Set(document[0].keys) == ["id", "name", "address", "nickname", "defaultRoom",
                                              "identity", "hasPasswords"])

        try checkWriteFailure(bookmark: bookmark, original: legacy, existing: metadata)
        checkUnsavedChanges(bookmark: bookmark)
        checkConnectionRouting()
        checkNetworkFailures()
        checkInviteRouting()
        print("PASS: bookmark identity fallback, password failure, and staged/canceled/stale draft isolation")
        print("PASS: system invite review, pending draft isolation, and invalid link handling")
        if CommandLine.arguments.contains("--without-keychain") { return }

        let store = BookmarkPasswordStore(service: "org.opents-project.tests.bookmarks." + UUID().uuidString)
        defer { try? store.remove(bookmark.id) }
        try store.save(.init(server: " server ", room: "room"), for: bookmark.id)
        let saved = try store.load(bookmark.id)
        precondition(saved?.server == " server " && saved?.room == "room")
        try store.save(.init(server: "", room: "new room"), for: bookmark.id)
        let updated = try store.load(bookmark.id)
        precondition(updated?.server == "" && updated?.room == "new room")
        try store.save(.init(server: "", room: ""), for: bookmark.id)
        let cleared = try store.load(bookmark.id)
        precondition(cleared == nil)
        print("PASS: legacy bookmark, explicit default/imported identity, metadata fields, and Keychain save/update/clear")
    }

    private static func checkNetworkFailures() {
        let address = #"Failed to connect to server at "rbq": "#
        for error in [#"Io(Os { code: 1, kind: PermissionDenied, message: "Operation not permitted" })"#,
                      #"Io(Os { code: 13, kind: PermissionDenied, message: "Permission denied" })"#] {
            let summary = ConnectionFailureSummary(address + "[\(error)]", nickname: "Tester")
            precondition(summary.title == "Network access blocked on this device" && summary.message != nil)
        }
        for error in ["Server refused connection: PermissionsClientInsufficient",
                      address + "[PermissionDenied]", address + "[Io(Os { code: 61, kind: ConnectionRefused, .. })]"] {
            let summary = ConnectionFailureSummary(error, nickname: "Tester")
            precondition(summary.title == "Connection failed" && summary.message == nil)
        }
        precondition(ConnectionFailureSummary("Failed to resolve address: DNS", nickname: "").title == "Couldn’t resolve server address")
        precondition(ConnectionFailureSummary(address + "[Io(Os { kind: NetworkUnreachable })]", nickname: "").title == "Network unavailable")
        precondition(ConnectionFailureSummary("Server refused connection: ConnectFailedBanned", nickname: "").title == "Banned from server")
        let host = String(localized: "The server ended the connection with a host message.")
        precondition(ConnectionFailureSummary(host + "\nServerInvalidPassword", nickname: "").title == "Connection closed")
        let kicked = String(localized: "Kicked from server")
        precondition(ConnectionFailureSummary(kicked + "\nConnection closed", nickname: "").title == "Kicked from server")
        print("PASS: network, server denial, ban, kick and host disconnect are distinguished")
    }

    private enum WriteFailure: Error { case denied }

    private static func checkUnsavedChanges(bookmark: ServerBookmark) {
        let login = ConnectionLogin(serverPassword: "server", defaultRoom: "Lobby", roomPassword: "room")
        let original = BookmarkEdit(bookmark: bookmark, login: login)
        var draft = bookmark
        var options = login
        func changed() -> Bool { BookmarkEdit(bookmark: draft, login: options) != original }
        precondition(!changed())
        draft.identity = .init(uid: nil)
        precondition(changed())
        draft = bookmark
        options.serverPassword = ""
        precondition(changed())
        options = login
        options.roomPassword = "changed"
        precondition(changed())
        options = login
        precondition(!changed())
    }

    private static func checkWriteFailure(bookmark: ServerBookmark, original: Data, existing: Data) throws {
        for (previous, login) in [(original, ConnectionLogin(serverPassword: "new", defaultRoom: "Room")),
                                  (existing, ConnectionLogin())] {
            var data = previous
            do {
                data = try ServerBookmark.updatedData(for: bookmark, login: login, in: data) { passwords, id in
                    precondition(id == bookmark.id && passwords.server == login.serverPassword)
                    throw WriteFailure.denied
                }
                preconditionFailure("A Keychain write failure must reach the form")
            } catch WriteFailure.denied {
                precondition(data == previous)
            }
        }
    }

    @MainActor
    private static func checkInviteRouting() {
        let tabs = ServerTabs()
        let source = tabs.selected
        source.model.address = "voice.example.org"
        source.model.nickname = "Local Nickname"
        source.model.login = ConnectionLogin(serverPassword: "original", defaultRoom: "Old Room")
        let identity = source.model.selectedIdentityUID

        tabs.requestConnection()
        let originalDraft = tabs.connection!
        tabs.openInvite(URL(string: "ts3server://new.example.org?port=10000&cid=5&token=ignored")!)
        precondition(tabs.connection?.id == originalDraft.id)
        precondition(!tabs.hasActiveConnection && tabs.entries.count == 1 && tabs.selected.id == source.id)

        tabs.connection = nil
        tabs.presentPendingInvite()
        let invite = tabs.connection!
        precondition(invite.id != originalDraft.id && invite.sourceID == source.id && !invite.canReplace)
        precondition(invite.address == "new.example.org:10000" && invite.nickname == "Local Nickname")
        precondition(invite.identityUID == identity && invite.login.defaultRoom == "/5")
        precondition(invite.login.serverPassword.isEmpty && invite.login.invitePrivilegeKey != nil)
        precondition(source.model.address == "voice.example.org" && source.model.login.serverPassword == "original")

        tabs.openInvite(URL(string: "ts3server://new.example.org?port=0")!)
        precondition(tabs.invalidInvite && tabs.connection?.id == invite.id)
    }

    @MainActor
    private static func checkConnectionRouting() {
        var started: [ServerModel] = []
        let tabs = ServerTabs(startConnection: { started.append($0) })
        let source = tabs.selected
        source.model.address = "127.0.0.1:20311"
        source.model.login = ConnectionLogin(serverPassword: "original", defaultRoom: "Room", roomPassword: "one")
        let fresh = tabs.newConnection()
        precondition(fresh.sourceID == source.id && !fresh.choosesSource)
        precondition(fresh.nickname == source.model.nickname && fresh.identityUID == source.model.selectedIdentityUID)
        precondition(fresh.address.isEmpty && fresh.login == ConnectionLogin())
        tabs.requestConnection()
        var draft = tabs.connection!
        precondition(draft.address.isEmpty && draft.login == ConnectionLogin())
        draft.address = "127.0.0.1:20310"
        draft.login.roomPassword = "replacement"
        tabs.connect(draft, replacingCurrent: true)
        let staged = tabs.connectionAttempt!
        precondition(started.count == 1 && started.first === staged && staged !== source.model)
        precondition(tabs.entries.count == 1 && tabs.selected.id == source.id)
        precondition(staged.login.roomPassword == "replacement" && source.model.login.roomPassword == "one")

        tabs.connection = nil
        tabs.connectionSheetDismissed()
        precondition(tabs.connectionAttempt == nil && tabs.selected.id == source.id)
        tabs.requestConnection()
        var newDraft = tabs.connection!
        newDraft.address = "127.0.0.1:20312"
        newDraft.login = ConnectionLogin(serverPassword: "second")
        tabs.connect(newDraft)
        let second = tabs.connectionAttempt!
        precondition(second !== staged && tabs.entries.count == 1 && tabs.selected.id == source.id)
        precondition(second.login.serverPassword == "second" && second.login.roomPassword.isEmpty)

        tabs.connect(draft, replacingCurrent: true)
        precondition(started.count == 2 && tabs.connectionAttempt === second && tabs.connection?.id == newDraft.id)
        precondition(tabs.entries.count == 1 && tabs.selected.id == source.id)
    }
}
