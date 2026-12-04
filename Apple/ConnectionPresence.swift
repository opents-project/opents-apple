/// The pending intent may change while a TS3 request is awaiting acknowledgement.
enum ConnectionPresence: Equatable {
    case active
    case automaticAway
    case manualAway(String)

    static func desired(isSelected: Bool, manualReason: String?, temporarilyReturned: Bool = false) -> Self {
        if temporarilyReturned { return .active }
        if let manualReason { return .manualAway(manualReason) }
        return isSelected ? .active : .automaticAway
    }
}
