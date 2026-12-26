import Foundation

/// Run once with "write" and once with "read" against the same empty scratch directory.
@main struct ChatStateCheck {
    private static let account = ChatAccount(server: "ts3:server-a:1", identity: "local-a")
    private static let room = ChatConversation.room(id: 17)
    private static let other = ChatConversation.room(id: 18)
    private static let peer = ChatConversation.direct(uid: "stable-peer")
    private static let firstReceivedAt = Date(timeIntervalSince1970: 1_700_000_000)

    @MainActor static func main() throws {
        let arguments = CommandLine.arguments
        precondition(arguments.count == 3, "Usage: ChatStateCheck write|read history-directory")
        checkConversationOrder()
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let store = ChatHistoryStore(directory: directory)
        switch arguments[1] {
        case "write": write(store)
        case "read":
            try read(store)
            let file = directory.appending(path: account.fileName)
            let stamp = Date(timeIntervalSince1970: 1)
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
            store.update(account) { $0.markRead(peer) }
            let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            precondition(modified == stamp, "Marking an already read thread rewrote the account")
        default: preconditionFailure("Expected write or read")
        }
    }

    private static func checkConversationOrder() {
        var state = ChatState()
        let first = ChatConversation.direct(uid: "a")
        let second = ChatConversation.direct(uid: "b")
        state.receive([
            line(1, .direct(clientId: 10, uid: "b"), "one", sender: "Élise"),
            line(2, .direct(clientId: 11, uid: "a"), "two", sender: "Élise"),
            line(3, .room(id: 17), "current"),
            line(4, .server, "server"),
        ], reading: nil, names: [:], receivedAt: firstReceivedAt)
        state.receive([line(5, .room(id: 18), "latest")], reading: nil, names: [other: "Zulu"],
                      receivedAt: firstReceivedAt.addingTimeInterval(1))
        state.setDraft("unfinished", for: second)
        func saved(_ query: String) -> [ChatConversation] {
            state.recentConversations(excluding: room, matching: query) { state[$0].name ?? "" }
        }
        precondition(saved("") == [other, first, second])
        precondition(saved("elise") == [first, second])
        precondition(saved("missing").isEmpty)
        precondition(state.unreadCount == 5 && state[second].draft == "unfinished")
    }

    @MainActor private static func write(_ store: ChatHistoryStore) {
        let isolatedIdentity = ChatAccount(server: account.server, identity: "local-b")
        let isolatedServer = ChatAccount(server: "ts3:server-a:2", identity: account.identity)
        store.update(isolatedIdentity) { $0.setDraft("other identity", for: .server) }
        store.update(isolatedServer) { $0.setDraft("other server", for: .server) }

        var observedUnread: Int?
        let observation = store.observe(account) { observedUnread = $0.unreadCount }
        store.update(account) { state in
            state.receive([
                line(1, .room(id: 17), "room only", sender: "Élise"),
                line(2, .server, "server only"),
                line(3, .room(id: 18), "other room"),
                line(4, .direct(clientId: 10, uid: "stable-peer"), "peer only", sender: "Élise"),
                line(5, .direct(clientId: 10, uid: "different-peer"), "reused client ID"),
            ], reading: room, names: [room: "Room A"], receivedAt: firstReceivedAt)
            state.setDraft("retry me", for: room)
            state.setDraft("next message", for: .server)
            state.setDraft("send this", for: peer)
        }
        precondition(observedUnread == 4)
        store.update(account) { state in
            let sentPeerRevision = state[peer].draftRevision
            let sentServerRevision = state[.server].draftRevision
            state.setDraft("", for: .server)
            state.setDraft("next message", for: .server)
            // A new transport session may start at ID 1 and assign a new client ID.
            state.receive([
                line(1, .direct(clientId: 28, uid: "stable-peer"), "peer after reconnect"),
                line(2, .direct(clientId: 28, uid: "stable-peer"), "send this", outgoing: true),
                line(3, .server, "previous message", outgoing: true),
                line(4, .server, "next message", outgoing: true),
            ], reading: nil, names: [:])
            precondition(state[peer].draft == "send this")
            state.clearSentDraft(for: peer, revision: sentPeerRevision)
            state.clearSentDraft(for: .server, revision: sentServerRevision)
        }
        precondition(observedUnread == 5)
        withExtendedLifetime(observation) {}
        print("Wrote scoped history, unread counts, and drafts across two connection epochs.")
    }

    @MainActor private static func read(_ store: ChatHistoryStore) throws {
        let state = store.load(account)
        precondition(state[room].lines.map(\.text) == ["room only"] && state[room].name == "Room A")
        precondition(state[other].lines.map(\.text) == ["other room"])
        precondition(state[.server].lines.map(\.text) == ["server only", "previous message", "next message"])
        precondition(state[peer].lines.map(\.text) == ["peer only", "peer after reconnect", "send this"])
        precondition(state[.direct(uid: "different-peer")].lines.map(\.text) == ["reused client ID"])
        let thread = state[room]
        precondition(thread.lines.first?.receivedAt == firstReceivedAt)
        let legacy = Data(#"{"id":"5012512D-6C12-435D-BDEC-5B2058E947E2","sender":"Member","text":"old message","outgoing":false}"#.utf8)
        let oldEntry = try JSONDecoder().decode(ChatState.Entry.self, from: legacy)
        precondition(oldEntry.text == "old message" && oldEntry.receivedAt == nil)
        let legacyThread = try JSONDecoder().decode(
            ChatState.Thread.self, from: Data(#"{"lines":[],"draft":"old draft","unread":0}"#.utf8)
        )
        precondition(legacyThread.draft == "old draft" && legacyThread.draftRevision == nil)
        let roomIDs = thread.lines.map(\.id)
        precondition(thread.messages(matching: "  ROOM ONLY\n").map(\.id) == roomIDs)
        precondition(thread.messages(matching: "elISE").map(\.id) == roomIDs)
        precondition(thread.messages(matching: "peer only").isEmpty)
        precondition(thread.messages(matching: " ").map(\.id) == roomIDs)
        precondition(state[peer].messages(matching: "elise").map(\.text) == ["peer only"])
        precondition(state[peer].messages(matching: "peer").map(\.text) == ["peer only", "peer after reconnect"])
        let entries = state.threads.values.flatMap(\.lines)
        precondition(Set(entries.map(\.id)).count == entries.count)
        precondition(state[room].unread == 0 && state[peer].unread == 2 && state.unreadCount == 5)
        precondition(state[room].draft == "retry me" && state[.server].draft == "next message" && state[peer].draft == nil)

        for (account, draft) in [
            (ChatAccount(server: account.server, identity: "local-b"), "other identity"),
            (ChatAccount(server: "ts3:server-a:2", identity: account.identity), "other server"),
        ] {
            let isolated = store.load(account)
            precondition(isolated[.server].draft == draft && isolated[.server].lines.isEmpty)
        }
        store.update(account) { $0.markRead(peer) }
        let reloaded = store.load(account)
        precondition(reloaded[peer].unread == 0 && reloaded[.server].unread == 1 && reloaded.unreadCount == 3)
        print("Cross-process restoration, timestamps, legacy history, scoped search, drafts and unread clearing passed.")
    }

    private static func line(_ id: UInt64, _ scope: ChatScope, _ text: String,
                             outgoing: Bool = false, sender: String = "Member") -> ChatLine {
        ChatLine(id: id, serverKey: account.server, outgoing: outgoing, scope: scope, sender: sender, text: text)
    }
}
