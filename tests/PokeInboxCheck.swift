import Foundation
@testable import OpenTS

@main
enum PokeInboxCheck {
    @MainActor static func main() {
        let tabs = ServerTabs(startConnection: { _ in preconditionFailure("Unexpected connection") })
        let inbox = tabs.pokeInbox
        let first = tabs.selected.model
        let second = ServerModel()
        let repeated = ClientPoke(sender: "Alice", senderUid: "alice", message: "Same")
        let anonymous = ClientPoke(sender: "Alice", senderUid: nil, message: "  \n")
        let start = ContinuousClock.now
        var cues: [RoomSound] = []
        func deliver(_ foreground: Bool, _ ms: Int) -> UUID? {
            first.enqueuePokes([repeated], foreground: foreground, now: start.advanced(by: .milliseconds(ms))) {
                cues.append($0)
            }
        }
        precondition(deliver(false, 0) != nil && cues == [.poke] && inbox.current == nil)
        precondition(deliver(true, 500) == nil && cues == [.poke] && inbox.current != nil)
        precondition(deliver(false, 1999) != nil && cues == [.poke])
        precondition(deliver(false, 2000) != nil && cues == [.poke, .poke])
        precondition(inbox.items.count == 4)
        inbox.clear()
        let a = inbox.receive([repeated], from: first)!
        let b = inbox.receive([repeated, anonymous], from: second)!
        precondition(inbox.items.count == 3 && inbox.items.last?.message == "")
        precondition(inbox.current?.id == a && inbox.items[1].id != a)
        inbox.collapse(a)
        precondition(inbox.items.count == 3 && inbox.current?.id == inbox.items[1].id)
        inbox.dismiss(inbox.items[1].id)
        precondition(inbox.current?.id == b && inbox.items.count == 2)
        inbox.reply(b)
        precondition(inbox.items.count == 2 && first.pendingChatNavigation == nil)
        inbox.present(b)
        precondition(inbox.current == nil && inbox.presentedID == b)
        inbox.receive([repeated], from: first)
        inbox.presentedID = nil
        precondition(inbox.current == nil && inbox.items.count == 3)
        inbox.removeBlocked(["alice"])
        precondition(inbox.items.map(\.id) == [b])
        inbox.present(a)
        precondition(inbox.presentedID == nil)

        let batch = (0..<24).map { ClientPoke(sender: "B", senderUid: "b", message: String($0)) }
        inbox.receive(batch, from: first)
        precondition(inbox.items.count == 21 && inbox.current?.message == "4")
        inbox.receive([repeated], from: first)
        precondition(inbox.items.count == 21 && inbox.current?.message == "5")
        inbox.collapse(a)
        precondition(inbox.current?.message == "5")
        first.disconnect()
        precondition(inbox.items.map(\.id) == [b])
        inbox.present(b)
        inbox.clear()
        precondition(inbox.items.isEmpty && inbox.presentedID == nil && inbox.current == nil)
        let background = inbox.receive([repeated], from: first, foreground: false)!
        precondition(inbox.current == nil && inbox.items.count == 1)
        inbox.present(background, highlight: true)
        precondition(inbox.presentedID == background && inbox.highlightedID == background)
        inbox.presentedID = nil
        precondition(inbox.highlightedID == nil)
        inbox.present(background)
        precondition(inbox.presentedID == background && inbox.highlightedID == nil)
        inbox.clear()

        let alice = RoomMember(clientId: 9, databaseId: 27, name: "Alice", isSelf: false, uid: "alice",
                               avatarRevision: nil, iconId: 0, awayMessage: nil, talkPower: 0, talkPowerGranted: false,
                               talkPowerRequest: nil, prioritySpeaker: false, isRecording: false, serverGroups: [],
                               roomGroup: nil, clientVersion: nil, opentsVersion: nil, clientPlatform: nil,
                               connectedSeconds: nil, inheritedRoomGroupFrom: nil, microphoneEnabled: true,
                               microphoneMuted: false, outputEnabled: true, outputMuted: false)
        let room = Room(id: 1, parent: 0, predecessor: 0, name: "Lobby", iconId: 0, codec: "OpusVoice",
                        audioSupported: true, kind: "Permanent", members: [alice.name], memberDetails: [alice],
                        subscribed: true, passwordRequired: false, topic: nil, description: nil, capacity: nil,
                        neededTalkPower: nil)
        let initial = Snapshot(server: "Fixture", serverKey: "poke-fixture", reconnecting: false, audioGeneration: 1,
                               rooms: [room], roomGroups: [], currentRoom: 1, peerIds: [], identityUid: "local", error: nil)
        first.applySnapshot(initial, previous: nil)
        let reply = inbox.receive([repeated], from: first)!
        precondition(inbox.current?.canReply == true)
        var duplicate = alice
        duplicate.clientId = 10
        var ambiguous = initial
        ambiguous.rooms[0].memberDetails.append(duplicate)
        first.applySnapshot(ambiguous, previous: initial)
        inbox.reply(reply)
        precondition(inbox.current?.canReply == false && first.pendingChatNavigation == nil)
        first.applySnapshot(initial, previous: ambiguous)
        precondition(inbox.current?.canReply == true)
        var reconnected = initial
        reconnected.audioGeneration = 2
        first.applySnapshot(reconnected, previous: initial)
        inbox.reply(reply)
        precondition(inbox.items.isEmpty && first.pendingChatNavigation == nil)
        print("Pokes: FIFO, expiry, duplicates, stale reply, blocking, per-connection limits and cleanup passed")
    }
}
