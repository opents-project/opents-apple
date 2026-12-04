import Foundation

@main
struct ConnectionPresenceCheck {
    static func main() {
        func states(selected: Int, manual: String?, count: Int = 3) -> [ConnectionPresence] {
            (0..<count).map { ConnectionPresence.desired(isSelected: $0 == selected, manualReason: manual) }
        }

        let initial = states(selected: 0, manual: nil)
        precondition(initial == [.active, .automaticAway, .automaticAway])
        precondition(states(selected: 1, manual: nil) == [.automaticAway, .active, .automaticAway])
        let manual = "稍后回来"
        precondition(states(selected: 1, manual: manual) == Array(repeating: .manualAway(manual), count: 3))
        precondition(states(selected: 2, manual: manual, count: 4) == Array(repeating: .manualAway(manual), count: 4))
        precondition(states(selected: 2, manual: "") == Array(repeating: .manualAway(""), count: 3))
        precondition(states(selected: 2, manual: nil) == [.automaticAway, .automaticAway, .active])

        precondition(ConnectionPresence.desired(isSelected: false, manualReason: nil,
                                                temporarilyReturned: true) == .active)
        precondition(ConnectionPresence.desired(isSelected: false, manualReason: manual,
                                                temporarilyReturned: true) == .active)
        precondition(ConnectionPresence.desired(isSelected: false, manualReason: "updated",
                                                temporarilyReturned: false) == .manualAway("updated"))
        precondition(ConnectionPresence.desired(isSelected: false, manualReason: nil,
                                                temporarilyReturned: false) == .automaticAway)

        // Completion of an old switch must be compared with the latest selection.
        let staleRequest = ConnectionPresence.desired(isSelected: false, manualReason: nil)
        let latest = ConnectionPresence.desired(isSelected: true, manualReason: nil)
        precondition(staleRequest != latest && latest == .active)
        print("Presence: selection, background, global reason, new connection, return, and stale intent checks passed")
    }
}
