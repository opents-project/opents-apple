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
        precondition(legacyLogin.serverPassword.isEmpty && legacyLogin.defaultChannel.isEmpty &&
                     legacyLogin.channelPassword.isEmpty)

        var bookmark = bookmarks[0]
        bookmark.identity = .init(uid: nil)
        bookmark.defaultChannel = "Parent/Child Room"
        bookmark.hasPasswords = true
        let explicitDefault = ServerBookmark.saved(from: try JSONEncoder().encode([bookmark]))[0]
        precondition(explicitDefault.identity != nil && explicitDefault.identity?.uid == nil)

        precondition(explicitDefault.connectionIdentity(fallingBackTo: "current") == nil)

        bookmark.identity = .init(uid: "synthetic-imported-uid")
        precondition(bookmark.connectionIdentity(fallingBackTo: "current") == "synthetic-imported-uid")
        let metadata = try JSONEncoder().encode([bookmark])
        precondition(ServerBookmark.saved(from: metadata) == [bookmark])
        let document = try JSONSerialization.jsonObject(with: metadata) as! [[String: Any]]
        precondition(Set(document[0].keys) == ["id", "name", "address", "nickname", "defaultChannel",
                                              "identity", "hasPasswords"])

        try checkWriteFailure(bookmark: bookmark, original: legacy, existing: metadata)
        checkConnectionRouting()
        checkInviteRouting()
        print("PASS: bookmark identity fallback, password failure, and staged/canceled/stale draft isolation")
        print("PASS: system invite review, pending draft isolation, and invalid link handling")
        if CommandLine.arguments.contains("--without-keychain") { return }

        let store = BookmarkPasswordStore(service: "org.opents-project.tests.bookmarks." + UUID().uuidString)
        defer { try? store.remove(bookmark.id) }
        try store.save(.init(server: " server ", channel: "channel"), for: bookmark.id)
        let saved = try store.load(bookmark.id)
        precondition(saved?.server == " server " && saved?.channel == "channel")
        try store.save(.init(server: "", channel: "new channel"), for: bookmark.id)
        let updated = try store.load(bookmark.id)
        precondition(updated?.server == "" && updated?.channel == "new channel")
        try store.save(.init(server: "", channel: ""), for: bookmark.id)
        let cleared = try store.load(bookmark.id)
        precondition(cleared == nil)
        print("PASS: legacy bookmark, explicit default/imported identity, metadata fields, and Keychain save/update/clear")
    }

    private enum WriteFailure: Error { case denied }

    private static func checkWriteFailure(bookmark: ServerBookmark, original: Data, existing: Data) throws {
        for (previous, login) in [(original, ConnectionLogin(serverPassword: "new", defaultChannel: "Room")),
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
        source.model.login = ConnectionLogin(serverPassword: "original", defaultChannel: "Old Room")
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
        precondition(invite.identityUID == identity && invite.login.defaultChannel == "/5")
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
        source.model.login = ConnectionLogin(serverPassword: "original", defaultChannel: "Room", channelPassword: "one")
        tabs.requestConnection()
        var draft = tabs.connection!
        draft.login.channelPassword = "replacement"
        tabs.connect(draft, replacingCurrent: true)
        let staged = tabs.connectionAttempt!
        precondition(started.count == 1 && started.first === staged && staged !== source.model)
        precondition(tabs.entries.count == 1 && tabs.selected.id == source.id)
        precondition(staged.login.channelPassword == "replacement" && source.model.login.channelPassword == "one")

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
        precondition(second.login.serverPassword == "second" && second.login.channelPassword.isEmpty)

        tabs.connect(draft, replacingCurrent: true)
        precondition(started.count == 2 && tabs.connectionAttempt === second && tabs.connection?.id == newDraft.id)
        precondition(tabs.entries.count == 1 && tabs.selected.id == source.id)
    }
}
