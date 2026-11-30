import Foundation

@main
enum LocalContactsCheck {
    @MainActor static func main() {
        let domain = "OpenTS.LocalContactsCheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let first = Data(repeating: 1, count: 20).base64EncodedString()
        let second = Data(repeating: 2, count: 20).base64EncodedString()
        let forgedName = "Same Nickname"
        let contacts = LocalContacts(defaults: defaults)
        contacts.set(.friend, uid: first, name: forgedName)
        contacts.set(.blocked, uid: second, name: forgedName)
        contacts.set(.blocked, uid: "ServerAdmin", name: forgedName)
        precondition(contacts.entries.count == 2)
        precondition(!contacts.isBlocked(first) && contacts.isBlocked(second))
        precondition(!contacts.isBlocked(nil) && !contacts.isBlocked(forgedName))
        precondition(LocalContacts.blockedUIDs(in: contacts.entries) == [second])

        let restarted = LocalContacts(defaults: defaults)
        precondition(restarted.entries == contacts.entries)
        restarted.set(.blocked, uid: first, name: "Updated nickname")
        precondition(restarted.entries[first]?.name == "Updated nickname")
        precondition(restarted.isBlocked(first))
        restarted.remove(uid: second)
        precondition(!restarted.isBlocked(second) && restarted.isBlocked(first))
        precondition(LocalContacts(defaults: defaults).entries == restarted.entries)
        print("PASS: local contacts are keyed by canonical UID and persist across reloads")
    }
}
