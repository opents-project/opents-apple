import Combine
import Foundation
import OSLog

struct WhisperHistoryEntry: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let outgoing: Bool
    let members: [String]
    let channels: [String]

    init(_ activity: WhisperActivity) {
        id = UUID()
        timestamp = Date(timeIntervalSince1970: TimeInterval(activity.timestampMs) / 1_000)
        outgoing = activity.outgoing
        members = activity.members
        channels = activity.channels
    }
}

@MainActor
final class WhisperHistoryStore: ObservableObject {
    static let shared = WhisperHistoryStore()

    @Published private(set) var changedAccount: ChatAccount?
    private let directory: URL
    private var pendingWrites: [ChatAccount: [WhisperHistoryEntry]] = [:]
    private let logger = Logger(subsystem: "org.opents", category: "WhisperHistory")
    private static let limit = 100

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "OpenTS/WhisperHistory-v1")) {
        self.directory = directory
    }

    func load(_ account: ChatAccount) -> [WhisperHistoryEntry] {
        pendingWrites[account] ?? (try? read(account)) ?? []
    }

    func append(_ events: [WhisperActivity], account: ChatAccount) {
        guard !events.isEmpty else { return }
        let persisted = Result { try read(account) }
        let existing = pendingWrites[account] ?? (try? persisted.get()) ?? []
        let entries = Array((existing + events.map(WhisperHistoryEntry.init)).suffix(Self.limit))
        update(entries, account: account, canReplace: (try? persisted.get()) != nil)
    }

    func clear(_ account: ChatAccount) {
        update([], account: account, canReplace: true)
    }

    private func read(_ account: ChatAccount) throws -> [WhisperHistoryEntry] {
        do {
            let data = try Data(contentsOf: file(for: account))
            return Array(try JSONDecoder().decode([WhisperHistoryEntry].self, from: data).suffix(Self.limit))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func update(_ entries: [WhisperHistoryEntry], account: ChatAccount, canReplace: Bool) {
        pendingWrites[account] = entries
        if canReplace {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(entries)
                try data.write(to: file(for: account), options: .atomic)
                pendingWrites[account] = nil
            } catch {
                logger.error("Could not save whisper history: \(error.localizedDescription, privacy: .private)")
            }
        }
        changedAccount = account
    }

    private func file(for account: ChatAccount) -> URL {
        directory.appending(path: account.fileName, directoryHint: .notDirectory)
    }
}
