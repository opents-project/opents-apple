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
        var channels: [UInt64: String] = [:]

        // Optional for presets saved before group destinations were supported.
        var serverGroups: [UInt64: String]?
        var channelGroups: [UInt64: String]?

        var id: Address { address }
        var hasTargets: Bool { !members.isEmpty || !channels.isEmpty || serverGroups?.isEmpty == false || channelGroups?.isEmpty == false }
    }

    var id = UUID()
    var name: String
    var destinations: [Destination] = []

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

struct TalkGroupDispatch<Route> {
    var routes: [Route] = []
    var unavailable: [TalkGroup.Destination] = []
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
                                               members: legacy.members, channels: legacy.channels)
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
