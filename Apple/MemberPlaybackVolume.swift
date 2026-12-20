import Foundation

/// One instance per audio generation. Database IDs only address the live mixer.
struct MemberPlaybackVolume {
    private let store: UserDefaults
    private let serverKey: String?
    private var restored: [UInt64: String] = [:]

    init(serverKey: String?, store: UserDefaults = .standard) {
        self.serverKey = serverKey
        self.store = store
    }

    private func key(for uid: String) -> String? {
        guard let serverKey, !serverKey.isEmpty, !uid.isEmpty else { return nil }
        return "memberPlaybackGain.v1.\(serverKey).\(uid)"
    }

    func setMix(_ mix: SpeakerMix, for member: RoomMember, voice: Voice) {
        guard !member.isSelf, member.databaseId != 0, mix.gain.isFinite, mix.pan.isFinite else { return }
        let previous = voice.speakerMix(databaseId: member.databaseId)
        voice.setSpeakerMix(databaseId: member.databaseId, mix: mix)
        guard previous.gain != mix.gain, let uid = member.uid, let key = key(for: uid) else { return }
        let gain = min(max(mix.gain, 0), 2)
        if gain == 1 {
            store.removeObject(forKey: key)
        } else {
            store.set(gain, forKey: key)
        }
    }

    mutating func restore(in rooms: [Room], voice: Voice) {
        guard serverKey != nil else { return }
        for room in rooms {
            for member in room.memberDetails where !member.isSelf && member.databaseId != 0 {
                let id = member.databaseId
                guard let uid = member.uid, restored[id] != uid, let key = key(for: uid) else { continue }
                let replaced = restored.updateValue(uid, forKey: id) != nil
                let saved = store.object(forKey: key) as? Float
                guard replaced || saved != nil else { continue }
                let gain = saved.flatMap { (0...2).contains($0) ? $0 : nil } ?? 1
                var mix = voice.speakerMix(databaseId: id)
                guard mix.gain != gain else { continue }
                mix.gain = gain
                voice.setSpeakerMix(databaseId: id, mix: mix)
            }
        }
    }
}
