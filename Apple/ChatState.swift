import Combine
import CryptoKit
import Darwin
import Foundation
import OSLog

enum ChatConversation: Codable, Hashable {
    case server
    case room(id: UInt64)
    case direct(uid: String)

    init(_ scope: ChatScope) {
        switch scope {
        case .server: self = .server
        case .room(let id): self = .room(id: id)
        case .direct(_, let uid): self = .direct(uid: uid)
        }
    }
}

struct ChatAccount: Hashable {
    let server: String
    let identity: String

    // The length prefix keeps the two identifiers unambiguous.
    var fileName: String {
        let key = "\(server.utf8.count).\(server)\(identity)"
        let hash = SHA256.hash(data: Data(key.utf8))
        return hash.map { String(format: "%02x", $0) }.joined() + ".json"
    }
}

struct ChatState: Codable, Equatable {
    struct Entry: Codable, Identifiable, Equatable {
        let id: UUID
        let sender: String
        let text: String
        let outgoing: Bool
        let receivedAt: Date?

        init(_ line: ChatLine, receivedAt: Date) {
            id = UUID()
            sender = line.sender
            text = line.text
            outgoing = line.outgoing
            self.receivedAt = receivedAt
        }
    }

    struct Thread: Codable, Equatable {
        var name: String?
        var lines: [Entry] = []
        var draft: String?
        var draftRevision: UUID?
        var unread = 0

        func messages(matching query: String) -> [Entry] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return lines }
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            return lines.filter {
                $0.sender.range(of: term, options: options, locale: .current) != nil
                    || $0.text.range(of: term, options: options, locale: .current) != nil
            }
        }
    }

    private(set) var threads: [ChatConversation: Thread] = [:]

    var unreadCount: Int { threads.values.reduce(0) { $0 + $1.unread } }

    subscript(_ conversation: ChatConversation) -> Thread {
        threads[conversation] ?? Thread()
    }

    func recentConversations(excluding current: ChatConversation?, matching term: String,
                             name: (ChatConversation) -> String) -> [ChatConversation] {
        threads.keys.filter {
            $0 != current && $0 != .server && (term.isEmpty || name($0).localizedStandardContains(term))
        }.sorted {
            let lhs = self[$0].lines.last?.receivedAt ?? .distantPast
            let rhs = self[$1].lines.last?.receivedAt ?? .distantPast
            if lhs != rhs { return lhs > rhs }
            let order = name($0).localizedStandardCompare(name($1))
            if order != .orderedSame { return order == .orderedAscending }
            // A receive batch shares a timestamp and different members can share a nickname.
            switch ($0, $1) {
            case let (.direct(a), .direct(b)): return a < b
            case let (.room(a), .room(b)): return a < b
            case (.direct, .room): return true
            default: return false
            }
        }
    }

    mutating func receive(_ batch: [ChatLine], reading: ChatConversation?, names: [ChatConversation: String],
                          receivedAt: Date = .now) {
        for line in batch {
            let conversation = ChatConversation(line.scope)
            var thread = self[conversation]
            if let name = names[conversation] {
                thread.name = name
            } else if case .direct = conversation, !line.outgoing {
                thread.name = line.sender
            }
            thread.lines.append(Entry(line, receivedAt: receivedAt))
            if thread.lines.count > 500 { thread.lines.removeFirst() }
            if !line.outgoing && reading != conversation {
                thread.unread += 1
            }
            threads[conversation] = thread
        }
    }

    mutating func setDraft(_ text: String, for conversation: ChatConversation) {
        var thread = self[conversation]
        thread.draft = text.isEmpty ? nil : text
        thread.draftRevision = text.isEmpty ? nil : UUID()
        threads[conversation] = thread
    }

    mutating func clearSentDraft(for conversation: ChatConversation, revision: UUID?) {
        guard var thread = threads[conversation], thread.draftRevision == revision else { return }
        thread.draft = nil
        thread.draftRevision = nil
        threads[conversation] = thread
    }

    mutating func name(_ conversation: ChatConversation, _ name: String) {
        threads[conversation, default: Thread()].name = name
    }

    mutating func markRead(_ conversation: ChatConversation) {
        threads[conversation]?.unread = 0
    }
}

@MainActor
final class ChatHistoryStore {
    static let shared = ChatHistoryStore()
    private let directory: URL
    private let changed = PassthroughSubject<(ChatAccount, ChatState), Never>()
    private var pendingWrites: [ChatAccount: ChatState] = [:]
    private let logger = Logger(subsystem: "org.opents", category: "ChatHistory")

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "OpenTS/ChatHistory-v1")) {
        self.directory = directory
    }

    func load(_ account: ChatAccount) -> ChatState {
        if let pending = pendingWrites[account] { return pending }
        do {
            return try read(account)
        } catch {
            logger.error("Could not read chat history: \(error.localizedDescription, privacy: .private)")
            return ChatState()
        }
    }

    func update(_ account: ChatAccount, _ edit: (inout ChatState) -> Void) {
        let persisted = Result { try read(account) }
        var state = pendingWrites[account] ?? (try? persisted.get()) ?? ChatState()
        edit(&state)
        do {
            // Preserve an existing file if it could not be read.
            if try persisted.get() != state {
                let data = try JSONEncoder().encode(state)
                try write(data, to: file(for: account))
            }
            pendingWrites[account] = nil
        } catch {
            pendingWrites[account] = state
            logger.error("Could not save chat history: \(error.localizedDescription, privacy: .private)")
        }
        changed.send((account, state))
    }

    func observe(_ account: ChatAccount, receive: @escaping (ChatState) -> Void) -> AnyCancellable {
        changed.filter { $0.0 == account }.sink { receive($0.1) }
    }

    private func read(_ account: ChatAccount) throws -> ChatState {
        do {
            return try JSONDecoder().decode(ChatState.self, from: Data(contentsOf: file(for: account)))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ChatState()
        }
    }

    private func write(_ data: Data, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        // Stage the replacement beside the history file so the rename is atomic.
        let temporary = directory.appending(path: ".\(UUID().uuidString).tmp", directoryHint: .notDirectory)
        defer { try? manager.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func file(for account: ChatAccount) -> URL {
        directory.appending(path: account.fileName, directoryHint: .notDirectory)
    }
}
