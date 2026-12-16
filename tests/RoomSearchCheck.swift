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
        print("Room search and member destinations passed")
    }
}
