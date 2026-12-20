import Foundation

@main
struct TalkGroupsCheck {
    static func main() {
        let one = TalkGroup.Destination(address: .init(server: "server-1", identity: "intel"),
                                        serverName: "Server 1", members: ["player": "Player"], rooms: [3: "Ops"])
        let down = TalkGroup.Destination(address: .init(server: "server-2", identity: "intel"),
                                         serverName: "Server 2", rooms: [3: "Ops"])
        let three = TalkGroup.Destination(address: .init(server: "server-3", identity: "intel"),
                                          serverName: "Server 3", members: ["player": "Player"])
        let empty = TalkGroup.Destination(address: .init(server: "current", identity: "intel"), serverName: "Current")
        let group = TalkGroup(name: "Coordination", destinations: [one, down, three, empty, one])
        var attempts: [TalkGroup.Address] = []
        let result = group.start { target -> String? in
            attempts.append(target.address)
            return target.address == down.address ? nil : target.address.server
        }
        precondition(attempts == [one.address, down.address, three.address])
        precondition(result.routes == ["server-1", "server-3"])
        precondition(result.unavailable == [down])
        let none = group.start { _ -> String? in nil }
        precondition(none.routes.isEmpty && none.unavailable.count == 3)

        let solo = TalkTargetSnapshot(address: one.address, serverName: one.serverName, targets: [
            .init(name: "M1", clients: ["m1"]),
            .init(name: "M2", clients: ["m2"]),
            .init(name: "Operations", room: 3),
            .init(name: "Night Watch", clients: ["m2", "m3"], groupMemberNames: ["m2": "M2", "m3": "M3"]),
        ])
        let otherIdentity = TalkTargetSnapshot(address: .init(server: one.address.server, identity: "alternate"),
                                               serverName: one.serverName, targets: [.init(name: "Dispatch", room: 4)])
        let remote = TalkTargetSnapshot(address: down.address, serverName: down.serverName,
                                        targets: [.init(name: "Ops", room: 3)])
        let partial = TalkDelivery([(solo, [3], ["m1", "m3"]), (otherIdentity, [], [])])
        precondition(partial.sent == ["M1, Operations, Night Watch"] && partial.failed == ["M2, Night Watch (M2), Dispatch"])
        let allSent = TalkDelivery([(solo, [3], ["m1", "m2", "m3"]), (otherIdentity, [4], [])])
        precondition(allSent.failed.isEmpty)
        let multi = TalkDelivery([(solo, [3], ["m1", "m2", "m3"]), (remote, [], [])])
        precondition(multi.sent == ["Server 1: M1, M2, Operations, Night Watch"])
        precondition(multi.failed == ["Server 2: Ops"])
        let allFailed = TalkDelivery([(solo, [], []), (remote, [], [])])
        precondition(allFailed.sent.isEmpty && allFailed.failed.count == 2)

        let suite = "OpenTS.TalkGroupsCheck.\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = TalkGroupStore(preferences: preferences)
        precondition(store.load().isEmpty)
        store.save([group])
        precondition(store.load() == [group])
        let data = try! JSONSerialization.data(withJSONObject: ["members": ["u": "Name"], "channels": [Any]()])
        preferences.set(data, forKey: "legacy")
        precondition(store.migrateTargets(key: "legacy", address: one.address, name: "Migrated"))
        precondition(!store.migrateTargets(key: "legacy", address: one.address, name: "Migrated"))
        precondition(store.load().last?.destinations.first?.members == ["u": "Name"])

        let legacyPreset = try! JSONEncoder().encode(group)
        let legacyDecoded = try! JSONDecoder().decode(TalkGroup.self, from: legacyPreset)
        precondition(!legacyDecoded.allowsContinuousTalk)
        var continuous = legacyDecoded
        continuous.allowsContinuousTalk = true
        store.save([continuous])
        precondition(store.load().first?.allowsContinuousTalk == true)
        continuous.allowsContinuousTalk = false
        store.save([continuous])
        precondition(store.load().first?.allowsContinuousTalk == false)

        let started = ContinuousClock.now
        let token = UUID()
        var press = TalkGroupPress(token: token, startedAt: started)
        precondition(press.token == token)
        precondition(press.keepsSending(at: started.advanced(by: .milliseconds(120)),
                                       allowsContinuousTalk: true, completed: true))
        precondition(TalkGroupPress.activationDelay == .milliseconds(150))
        precondition(press.keepsSending(at: started.advanced(by: .milliseconds(250)),
                                       allowsContinuousTalk: true, completed: true))
        precondition(!press.keepsSending(at: started.advanced(by: .milliseconds(120)),
                                        allowsContinuousTalk: false, completed: true))
        precondition(!press.keepsSending(at: started.advanced(by: .milliseconds(120)),
                                        allowsContinuousTalk: true, completed: false))
        precondition(!press.keepsSending(at: started.advanced(by: .milliseconds(350)),
                                        allowsContinuousTalk: true, completed: true))
        // A fast swipe can first cross the threshold in the final pointer sample.
        precondition(!press.keepsSending(at: started.advanced(by: .milliseconds(120)),
                                        allowsContinuousTalk: true, completed: true, releaseDistance: 13))
        precondition(press.keepsSending(at: started.advanced(by: .milliseconds(120)),
                                       allowsContinuousTalk: true, completed: true, releaseDistance: 12))
        press.trackMovement(13)
        precondition(!press.keepsSending(at: started.advanced(by: .milliseconds(120)),
                                        allowsContinuousTalk: true, completed: true))

        var segment = OutgoingTalkSegment()
        let frame = Array(repeating: Float(0.5), count: 960)
        var lengths: [Int] = []
        var recipients: [[String]] = []
        func save(_ data: Data, _ targets: [String], _: Date) {
            lengths.append(data.count / 2)
            recipients.append(targets)
        }
        for _ in 0..<4500 { segment.append(frame, targets: ["A", "B"], emit: save) }
        segment.append(frame, targets: ["B"], emit: save)
        segment.append(frame, targets: [], emit: save)
        segment.finish(save)
        precondition(lengths == [60 * 16000, 30 * 16000, 320])
        precondition(recipients == [["A", "B"], ["A", "B"], ["B"]])
        print("Talk groups: persistence, partial failure, duplicate and no-fallback checks passed")
    }
}
