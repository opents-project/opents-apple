import Foundation

/// A window of UI observations, not a packet trace. Never retain member or server identifiers.
struct QualityHistory {
    struct Sample {
        let ping: Double?
        let variation: Double?
        let incoming: Double?
        let outgoing: Double?

        init(ping: Double?, variation: Double?, incoming: Float?, outgoing: Float?) {
            self.ping = ping.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            self.variation = variation.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            self.incoming = incoming.flatMap { (0...1).contains($0) ? Double($0) * 100 : nil }
            self.outgoing = outgoing.flatMap { (0...1).contains($0) ? Double($0) * 100 : nil }
        }
    }

    static let capacity = 60
    private(set) var samples: [Sample] = []
    private var lastTick: TimeInterval?

    mutating func observe(_ sample: Sample, at tick: TimeInterval) {
        if let lastTick {
            let interval = tick - lastTick
            // Timeline re-rendering can repeat a tick. Start fresh after suspension.
            if interval >= 0 && interval < 0.5 { return }
            if interval < 0 || interval > 2 { samples.removeAll(keepingCapacity: true) }
        }
        lastTick = tick
        if samples.count == Self.capacity { samples.removeFirst() }
        samples.append(sample)
    }

    var diagnostics: String? {
        func format(_ value: Double?) -> String {
            value.map { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? "—"
        }
        func line(_ label: String, _ field: KeyPath<Sample, Double?>) -> String? {
            let values = samples.compactMap { $0[keyPath: field] }
            guard let peak = values.max() else { return nil }
            return "\(label)  \(format(samples.last?[keyPath: field])) / \(format(peak))  (n=\(values.count))"
        }
        let lines = [
            line("Ping (ms)", \.ping), line("RTT deviation (ms)", \.variation),
            line("Incoming loss (%)", \.incoming), line("Outgoing loss (%)", \.outgoing),
        ].compactMap { $0 }
        guard !lines.isEmpty else { return nil }
        return (["OpenTS · latest / peak"] + lines).joined(separator: "\n")
    }
}
