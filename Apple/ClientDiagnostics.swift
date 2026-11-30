import SwiftUI

@MainActor
final class ClientDiagnostics: ObservableObject {
    static let shared = ClientDiagnostics()

    enum Event: String, Codable {
        case connecting, identityUnavailable, connected, reconnecting, reconnected, disconnected, connectionFailed
    }

    struct Entry: Identifiable, Codable {
        let id: UUID
        let date: Date
        let connection: Int
        let event: Event
    }

    @Published private(set) var entries: [Entry]
    private let defaults: UserDefaults
    private var nextConnection: Int
    private static let storageKey = "clientDiagnostics.v1"
    private static let limit = 500

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let data = defaults.data(forKey: Self.storageKey)
        let saved = data.flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        let recent = Array(saved.suffix(Self.limit))
        entries = recent
        nextConnection = recent.map(\.connection).max() ?? 0
    }

    func begin() -> Int {
        nextConnection += 1
        record(.connecting, connection: nextConnection)
        return nextConnection
    }

    func record(_ event: Event, connection: Int) {
        if entries.count == Self.limit { entries.removeFirst() }
        entries.append(Entry(id: UUID(), date: .now, connection: connection, event: event))
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    func clear() {
        entries.removeAll()
        defaults.removeObject(forKey: Self.storageKey)
    }

    var report: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        return (["OpenTS \(version) · \(ProcessInfo.processInfo.operatingSystemVersionString)"] +
                entries.map { "\($0.date.ISO8601Format()) [\($0.connection)] \($0.event.rawValue)" })
            .joined(separator: "\n")
    }
}

extension ClientDiagnostics.Event {
    var label: LocalizedStringKey {
        switch self {
        case .connecting: "Connecting…"
        case .identityUnavailable: "Could not open the selected identity."
        case .connected: "Connected"
        case .reconnecting: "Reconnecting…"
        case .reconnected: "Reconnected"
        case .disconnected: "Disconnected"
        case .connectionFailed: "Connection failed"
        }
    }
}

struct ClientDiagnosticsView: View {
    static let windowID = "client-diagnostics"
    @ObservedObject private var diagnostics = ClientDiagnostics.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingClear = false

    var body: some View {
        NavigationStack {
            Group {
                if diagnostics.entries.isEmpty {
                    ContentUnavailableView("No diagnostic events", systemImage: "list.bullet.rectangle")
                } else {
                    List(diagnostics.entries.reversed()) { entry in
                        LabeledContent {
                            Text(entry.date, format: .dateTime.hour().minute().second())
                                .monospacedDigit()
                        } label: {
                            HStack {
                                Text(verbatim: "#\(entry.connection)").foregroundStyle(.secondary)
                                Text(entry.event.label)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Client diagnostics")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                #endif
                ToolbarItem {
                    ShareLink(item: diagnostics.report) {
                        Label("Share client diagnostics", systemImage: "square.and.arrow.up")
                    }
                    .disabled(diagnostics.entries.isEmpty)
                }
                ToolbarItem {
                    Button("Clear", systemImage: "trash") { confirmingClear = true }
                        .disabled(diagnostics.entries.isEmpty)
                }
            }
            .confirmationDialog("Clear client diagnostics?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear", role: .destructive, action: diagnostics.clear)
            }
        }
    }
}
