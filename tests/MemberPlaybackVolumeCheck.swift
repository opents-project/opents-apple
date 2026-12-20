import Foundation
@testable import OpenTS

private final class TestVoice: Voice, @unchecked Sendable {
    var mixes: [UInt64: SpeakerMix] = [:]
    var reads = 0
    override func speakerMix(databaseId: UInt64) -> SpeakerMix {
        reads += 1
        return mixes[databaseId] ?? SpeakerMix(gain: 1, pan: 0, muted: false)
    }

    override func setSpeakerMix(databaseId: UInt64, mix: SpeakerMix) {
        mixes[databaseId] = mix
    }
}

@main struct MemberPlaybackVolumeCheck {
    static func main() throws {
        let suite = CommandLine.arguments.dropFirst().first ?? "org.opents-project.tests.memberVolume.\(UUID())"
        let store = UserDefaults(suiteName: suite)!
        var volume = MemberPlaybackVolume(serverKey: "ts3:A:1", store: store)
        let voice = TestVoice(noHandle: .init())
        var alice = RoomMember(clientId: 9, databaseId: 27, name: "Alice", isSelf: false, uid: "alice",
                               avatarRevision: nil, iconId: 0, awayMessage: nil, talkPower: 0, talkPowerGranted: false,
                               talkPowerRequest: nil, prioritySpeaker: false, isRecording: false, serverGroups: [],
                               roomGroup: nil, clientVersion: nil, opentsVersion: nil, clientPlatform: nil,
                               connectedSeconds: nil, inheritedRoomGroupFrom: nil, microphoneEnabled: true,
                               microphoneMuted: false, outputEnabled: true, outputMuted: false)
        func rooms(_ members: [RoomMember]) -> [Room] {
            [Room(id: 1, parent: 0, predecessor: 0, name: "Room", iconId: 0, codec: "OpusVoice",
                  audioSupported: true, kind: "Permanent", members: members.map(\.name), memberDetails: members,
                  subscribed: true, passwordRequired: false, topic: nil, description: nil, capacity: nil,
                  neededTalkPower: nil)]
        }
        var bob = alice
        bob.uid = "bob"
        bob.databaseId = 28
        if CommandLine.arguments.count == 2 {
            volume.restore(in: rooms([alice, bob]), voice: voice)
            precondition(voice.mixes[27] == SpeakerMix(gain: 1.75, pan: 0, muted: false))
            precondition(voice.mixes[28]?.gain == 0)
            return
        }

        defer { store.removePersistentDomain(forName: suite) }
        let adjusted = SpeakerMix(gain: 1.75, pan: 0.5, muted: true)
        var anonymous = alice
        anonymous.uid = nil
        volume.setMix(adjusted, for: anonymous, voice: voice)
        precondition(voice.mixes[27] == adjusted)
        MemberPlaybackVolume(serverKey: nil, store: store).setMix(adjusted, for: bob, voice: voice)
        precondition(store.persistentDomain(forName: suite)?.isEmpty != false)

        voice.mixes.removeAll()
        volume.setMix(adjusted, for: alice, voice: voice)
        volume.setMix(SpeakerMix(gain: 0, pan: 0, muted: false), for: bob, voice: voice)
        precondition(store.synchronize())
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [suite]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0)

        let next = TestVoice(noHandle: .init())
        var other = MemberPlaybackVolume(serverKey: "ts3:B:1", store: store)
        other.restore(in: rooms([alice, bob]), voice: next)
        precondition(next.mixes.isEmpty)
        volume = MemberPlaybackVolume(serverKey: "ts3:A:1", store: store)
        volume.restore(in: rooms([bob]), voice: next)
        precondition(next.mixes[28]?.gain == 0)
        alice.clientId = 11
        alice.databaseId = 31
        alice.name = "Renamed"
        next.mixes[31] = SpeakerMix(gain: 1, pan: -0.25, muted: true)
        volume.restore(in: rooms([bob, alice]), voice: next)
        precondition(next.mixes[31] == SpeakerMix(gain: 1.75, pan: -0.25, muted: true))
        let reads = next.reads
        volume.restore(in: rooms([alice, bob]), voice: next)
        precondition(next.reads == reads)
        let normal = SpeakerMix(gain: 1, pan: 0, muted: false)
        volume.setMix(normal, for: alice, voice: next)
        volume.setMix(normal, for: bob, voice: next)
        precondition(store.persistentDomain(forName: suite)?.isEmpty != false)
        print("Member volume restart, identity isolation, late join, live controls and reset passed")
    }
}
