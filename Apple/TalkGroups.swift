import Foundation

/// An on-device preset. IDs stay scoped to the server and sending identity.
struct TalkGroup: Codable, Identifiable, Equatable {
    struct Address: Codable, Equatable, Hashable {
        let server: String
        let identity: String
    }

    struct Destination: Codable, Equatable, Identifiable {
        let address: Address
        var serverName: String
        var members: [String: String] = [:]
        var rooms: [UInt64: String] = [:]

        // Optional for presets saved before group destinations were supported.
        var serverGroups: [UInt64: String]?
        var roomGroups: [UInt64: String]?

        var id: Address { address }
        var hasTargets: Bool { !members.isEmpty || !rooms.isEmpty || serverGroups?.isEmpty == false || roomGroups?.isEmpty == false }
    }

    var id = UUID()
    var name: String
    var destinations: [Destination] = []
    // Missing in older presets. Only the enabled state needs to be persisted.
    var continuousTalkAllowed: Bool?

    var allowsContinuousTalk: Bool {
        get { continuousTalkAllowed == true }
        set { continuousTalkAllowed = newValue ? true : nil }
    }

    /// Attempt only explicitly configured routes. One failure never cancels the rest.
    func start<Route>(_ open: (Destination) -> Route?) -> TalkGroupDispatch<Route> {
        var result = TalkGroupDispatch<Route>()
        var attempted: Set<Address> = []
        for destination in destinations where destination.hasTargets && attempted.insert(destination.address).inserted {
            if let route = open(destination) {
                result.routes.append(route)
            } else {
                result.unavailable.append(destination)
            }
        }
        return result
    }
}

struct TalkGroupPress {
    static let activationDelay: Duration = .milliseconds(150)
    private static let tapSlop: CGFloat = 12
    private static let continuousTapLimit: Duration = .milliseconds(350)
    let token: UUID
    let startedAt: ContinuousClock.Instant
    private(set) var moved = false

    mutating func trackMovement(_ distance: CGFloat) {
        if distance > Self.tapSlop { moved = true }
    }

    func keepsSending(at release: ContinuousClock.Instant, allowsContinuousTalk: Bool, completed: Bool,
                      releaseDistance: CGFloat = 0) -> Bool {
        completed && allowsContinuousTalk && !moved && releaseDistance <= Self.tapSlop
            && startedAt.duration(to: release) < Self.continuousTapLimit
    }
}

struct TalkGroupDispatch<Route> {
    var routes: [Route] = []
    var unavailable: [TalkGroup.Destination] = []
}

struct TalkTargetSnapshot {
    struct Target {
        let name: String
        var room: UInt64?
        var clients: Set<String> = []
        var groupMemberNames: [String: String]? = nil

        func delivery(rooms: Set<UInt64>, clients: Set<String>) -> (sent: Bool, failure: String?) {
            if let room {
                return rooms.contains(room) ? (true, nil) : (false, name)
            }
            guard !self.clients.isDisjoint(with: clients) else { return (false, name) }
            if let groupMemberNames {
                let missing = self.clients.subtracting(clients).compactMap { groupMemberNames[$0] }.sorted()
                if !missing.isEmpty {
                    return (true, String(localized: "\(name) (\(missing.joined(separator: ", ")))"))
                }
            }
            return (true, nil)
        }
    }

    let address: TalkGroup.Address
    let serverName: String
    let targets: [Target]
}

struct TalkDelivery: Sendable {
    var sent: [String] = []
    var failed: [String] = []

    init(_ attempts: [(TalkTargetSnapshot, Set<UInt64>, Set<String>)]) {
        let multipleServers = Set(attempts.map { $0.0.address.server }).count > 1
        var sentByServer: [String: [String]] = [:]
        var failedByServer: [String: [String]] = [:]
        var serverOrder: [String] = []
        var serverNames: [String: String] = [:]
        for (snapshot, rooms, clients) in attempts {
            let key = snapshot.address.server
            if serverNames[key] == nil {
                serverNames[key] = snapshot.serverName
                serverOrder.append(key)
            }
            for target in snapshot.targets {
                let result = target.delivery(rooms: rooms, clients: clients)
                if result.sent { sentByServer[key, default: []].append(target.name) }
                if let failure = result.failure { failedByServer[key, default: []].append(failure) }
            }
        }
        func labels(_ byServer: [String: [String]]) -> [String] {
            serverOrder.compactMap { key in
                guard let names = byServer[key], !names.isEmpty else { return nil }
                let joined = names.joined(separator: ", ")
                return multipleServers ? (serverNames[key] ?? key) + ": " + joined : joined
            }
        }
        sent = labels(sentByServer)
        failed = labels(failedByServer)
    }
}

struct TalkGroupStore {
    static let key = "talkGroups.v1"
    var preferences = UserDefaults.standard

    func load() -> [TalkGroup] {
        guard let data = preferences.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([TalkGroup].self, from: data)) ?? []
    }

    @discardableResult
    func migrateTargets(key: String, address: TalkGroup.Address, name: String) -> Bool {
        struct Legacy: Decodable {
            let members: [String: String]
            let channels: [UInt64: String]
        }
        guard let data = preferences.data(forKey: key),
              let legacy = try? JSONDecoder().decode(Legacy.self, from: data) else { return false }
        let destination = TalkGroup.Destination(address: address, serverName: name,
                                               members: legacy.members, rooms: legacy.channels)
        guard destination.hasTargets else { return false }
        var groups = load()
        groups.append(TalkGroup(name: name, destinations: [destination]))
        guard let encoded = try? JSONEncoder().encode(groups) else { return false }
        preferences.set(encoded, forKey: Self.key)
        preferences.removeObject(forKey: key)
        return true
    }

    func save(_ groups: [TalkGroup]) {
        if let data = try? JSONEncoder().encode(groups) {
            preferences.set(data, forKey: Self.key)
        }
    }
}

/// Keeps 20 ms capture frames in bounded, 16 kHz mono clips.
struct OutgoingTalkSegment {
    private var samples: [Int16] = []
    private var targets: [String] = []
    private var start = Date()

    mutating func append(_ frame: [Float], targets current: [String], emit: (Data, [String], Date) -> Void) {
        guard frame.count == 960 || frame.count == 1920 else { return }
        if targets != current || samples.count >= 16_000 * 60 {
            finish(emit)
            targets = current
        }
        guard !current.isEmpty else { return }
        if samples.isEmpty { start = Date() }
        let strideLength = frame.count / 320
        for index in stride(from: 0, to: frame.count, by: strideLength) {
            var sum: Float = 0
            for i in index..<(index + strideLength) { sum += frame[i] }
            let value = sum / Float(strideLength)
            samples.append(value.isFinite ? Int16(max(-1, min(1, value)) * 32767) : 0)
        }
    }

    mutating func finish(_ emit: (Data, [String], Date) -> Void) {
        guard !samples.isEmpty else { return }
        emit(samples.withUnsafeBytes { Data($0) }, targets, start)
        samples.removeAll(keepingCapacity: true)
    }
}
