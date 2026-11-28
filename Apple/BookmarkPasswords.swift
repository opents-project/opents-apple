import Foundation
import Security

struct BookmarkPasswords: Codable {
    var server: String
    var channel: String

    var isEmpty: Bool { server.isEmpty && channel.isEmpty }
}

struct BookmarkPasswordStore {
    var service = "org.opents-project.opents.bookmark-passwords.v1"

    private func item(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString]
    }

    func load(_ id: UUID) throws -> BookmarkPasswords? {
        var query = item(id)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw failure(errSecDecode) }
        return try JSONDecoder().decode(BookmarkPasswords.self, from: data)
    }

    func save(_ passwords: BookmarkPasswords, for id: UUID) throws {
        if passwords.isEmpty { try remove(id); return }
        let data = try JSONEncoder().encode(passwords)
        let query = item(id)
        let attributes: [CFString: Any] = [kSecValueData: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var record = query
            record[kSecValueData] = data
            record[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(record as CFDictionary, nil)
            if added == errSecDuplicateItem {
                try check(SecItemUpdate(query as CFDictionary, attributes as CFDictionary))
            } else {
                try check(added)
            }
        } else {
            try check(status)
        }
    }

    func remove(_ id: UUID) throws {
        let status = SecItemDelete(item(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw failure(status) }
    }

    func failure(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Couldn’t access bookmark passwords in Keychain.")])
    }
}
