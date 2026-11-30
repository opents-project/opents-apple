import Combine
import Foundation

enum LocalContactKind: String, Codable {
    case friend, blocked
}

struct LocalContact: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let kind: LocalContactKind

    // A normal TeamSpeak identity is the canonical Base64 form of a 20-byte UID.
    // The server also has special identities such as ServerAdmin.
    static func validUID(_ uid: String?) -> String? {
        guard let uid, let bytes = Data(base64Encoded: uid), bytes.count == 20,
              bytes.base64EncodedString() == uid else { return nil }
        return uid
    }
}

@MainActor
final class LocalContacts: ObservableObject {
    static let shared = LocalContacts()
    private static let storageKey = "localContacts.v1"

    @Published private(set) var entries: [String: LocalContact]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([String: LocalContact].self, from: $0) }
        self.entries = (saved ?? [:]).filter { uid, contact in
            uid == LocalContact.validUID(contact.id)
        }
    }

    func isBlocked(_ uid: String?) -> Bool {
        guard let uid else { return false }
        return entries[uid]?.kind == .blocked
    }

    static func blockedUIDs(in entries: [String: LocalContact]) -> [String] {
        entries.values.filter { $0.kind == .blocked }.map(\.id)
    }

    func set(_ kind: LocalContactKind, uid: String, name: String) {
        guard LocalContact.validUID(uid) != nil else { return }
        var updated = entries
        updated[uid] = LocalContact(id: uid, name: name, kind: kind)
        save(updated)
    }

    func remove(uid: String) {
        var updated = entries
        updated.removeValue(forKey: uid)
        save(updated)
    }

    private func save(_ updated: [String: LocalContact]) {
        guard updated != entries, let data = try? JSONEncoder().encode(updated) else { return }
        defaults.set(data, forKey: Self.storageKey)
        entries = updated
    }
}
