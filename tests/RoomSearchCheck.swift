import Foundation
@testable import OpenTS

@main struct RoomSearchCheck {
    static func main() {
        let alice = RoomMember(clientId: 9, databaseId: 27, name: "Alice", isSelf: false, uid: "alice",
                               avatarRevision: nil, iconId: 0, awayMessage: nil, talkPower: 0, talkPowerGranted: false,
                               talkPowerRequest: nil, prioritySpeaker: false, isRecording: false, serverGroups: [],
                               roomGroup: nil, clientVersion: nil, opentsVersion: nil, clientPlatform: nil,
                               connectedSeconds: nil, inheritedRoomGroupFrom: nil, microphoneEnabled: true,
                               microphoneMuted: false, outputEnabled: true, outputMuted: false)
        func room(_ id: UInt64, _ parent: UInt64, _ name: String, _ users: [RoomMember] = []) -> Room {
            Room(id: id, parent: parent, predecessor: 0, name: name, iconId: 0, codec: "OpusVoice",
                 audioSupported: true, kind: "Permanent", members: users.map(\.name), memberDetails: users,
                 subscribed: true, passwordRequired: false, topic: nil, description: nil, capacity: nil,
                 neededTalkPower: nil)
        }
        let roots = RoomNode.tree([room(1, 0, "OpenTS"), room(2, 1, "大厅", [alice]), room(3, 0, "大厅")])
        func matches(_ query: String) -> [RoomSearchMatch] {
            RoomSearchMatch.find(query, in: roots, generation: 5)
        }
        precondition(matches(" \n ").isEmpty && matches("absent").isEmpty)
        precondition(matches("大厅").map(\.id) == [.room(2), .room(3)])
        let results = matches("  aLICE  ")
        precondition(results.count == 1 && results[0].roomID == 2)
        precondition(results[0].id == .member(MemberSelection(alice, generation: 5)))
        precondition(results[0].context == "OpenTS / 大厅")
        let destinations = MemberDestination.choices(in: roots, excluding: 1)
        precondition(destinations.map(\.id) == [2, 3])
        precondition(destinations.map(\.path) == ["OpenTS / 大厅", "大厅"])
        precondition(MemberDestination.choices(in: roots, excluding: 1, query: " openTS ") == [destinations[0]])
        precondition(MemberDestination.choices(in: roots, excluding: 2, query: "大厅") == [destinations[1]])
        precondition(MemberDestination.choices(in: roots, excluding: 1, query: "Alice").isEmpty)
        var large = (0..<300).map { i -> Room in
            let id = UInt64(i + 1)
            let members = stride(from: i, to: 1000, by: 300).map { j -> RoomMember in
                var member = alice
                member.databaseId = UInt64(j + 1)
                member.clientId = UInt16(j + 1)
                member.name = "Member \(j)"
                return member
            }
            var result = room(id, 0, "Room \(i)", members)
            result.parent = i % 10 == 0 ? 0 : UInt64(i / 10 * 10 + 1)
            result.predecessor = i % 10 == 0 ? (i == 0 ? 0 : id - 10) : (i % 10 == 1 ? 0 : id - 1)
            return result
        }
        var tree = RoomNode.tree(large)
        func measure(_ label: String, _ action: (Int) -> Void) {
            let start = ContinuousClock.now
            for index in 0..<100 { action(index) }
            print(label, start.duration(to: .now), "per 100")
        }
        measure("search") { i in
            let hits = RoomSearchMatch.find("Member \(900 + i)", in: tree, generation: 7)
            precondition(hits.count == 1 && hits[0].roomID == UInt64(i + 1))
        }
        measure("expand") { i in
            var expansion = RoomExpansion(defaultOpen: false)
            for entry in large { expansion.setOpen(true, for: entry.id) }
            precondition(expansion.exceptions.count == 300 && expansion.contains(UInt64(i + 1)))
            precondition(RoomNode.path(to: 300, in: tree) == [291, 300])
        }
        measure("refresh") { i in
            large[i].memberDetails[0].microphoneMuted.toggle()
            tree = RoomNode.tree(large, reusing: tree)
            precondition(tree[i / 10].id == UInt64(i / 10 * 10 + 1))
        }
        measure("refresh + repeated search") { i in
            large[i].memberDetails[0].microphoneMuted.toggle()
            tree = RoomNode.tree(large, reusing: tree)
            let hits = RoomSearchMatch.find("Member 999", in: tree, generation: 7)
            precondition(hits.count == 1 && hits[0].roomID == 100)
        }
        let first = tree[0]
        large[0].memberDetails[0].microphoneMuted.toggle()
        tree = RoomNode.tree(large, reusing: tree)
        precondition(first.search === tree[0].search)
        precondition(first.room.memberDetails[0].microphoneMuted != tree[0].room.memberDetails[0].microphoneMuted)
        // Same member name, new identity and ancestor. Cached name hits must resolve against the new tree.
        large[90].name = "New parent"
        large[99].memberDetails[3].clientId = 1200
        large[99].memberDetails[3].databaseId = 1200
        tree = RoomNode.tree(large, reusing: tree)
        let changed = RoomSearchMatch.find("Member 999", in: tree, generation: 8)
        precondition(changed.map(\.id) == [.member(MemberSelection(large[99].memberDetails[3], generation: 8))])
        precondition(changed[0].context == "New parent / Room 99")
        large[99].memberDetails[3].name = "Renamed"
        tree = RoomNode.tree(large, reusing: tree)
        precondition(RoomSearchMatch.find("Member 999", in: tree, generation: 8).isEmpty)
        large[99].parent = 1
        large[99].predecessor = 10
        tree = RoomNode.tree(large, reusing: tree)
        precondition(RoomNode.path(to: 100, in: tree) == [1, 100])
        large.removeLast()
        tree = RoomNode.tree(large, reusing: tree)
        precondition(RoomNode.path(to: 300, in: tree) == nil)
        large.append(room(301, 0, "New room"))
        tree = RoomNode.tree(large, reusing: tree)
        precondition(RoomNode.path(to: 301, in: tree) == [301])
        print("Room search and member destinations passed")
    }
}
