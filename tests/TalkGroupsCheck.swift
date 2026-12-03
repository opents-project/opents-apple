import Foundation

@main
struct TalkGroupsCheck {
    static func main() {
        let one = TalkGroup.Destination(address: .init(server: "server-1", identity: "intel"),
                                        serverName: "Server 1", members: ["player": "Player"], channels: [3: "Ops"])
        let down = TalkGroup.Destination(address: .init(server: "server-2", identity: "intel"),
                                         serverName: "Server 2", channels: [3: "Ops"])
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
