import Combine
import Foundation

struct PokeReminder: Identifiable, Equatable {
    let id = UUID()
    let sender: String
    let message: String
    fileprivate let connectionID: UUID
    fileprivate let uid: String?
    fileprivate var queued = true
    fileprivate(set) var server: String?
    fileprivate(set) var canReply = false
}

/// Transient reminders are shared by the tabs, never written to chat history.
@MainActor
final class PokeInbox: ObservableObject {
    weak var tabs: ServerTabs?
    @Published private(set) var items: [PokeReminder] = []
    @Published var presentedID: UUID? {
        didSet { if presentedID == nil { highlightedID = nil } }
    }
    private(set) var highlightedID: UUID?

    var current: PokeReminder? {
        presentedID == nil ? items.first(where: \.queued) : nil
    }

    @discardableResult
    func receive(_ pokes: [ClientPoke], from model: ServerModel, foreground: Bool = true) -> UUID? {
        guard !pokes.isEmpty else { return nil }
        let source = model.notificationConnectionID
        var next = items
        // Keep the existing bound per connection. One busy server must not evict another's events.
        let incoming = pokes.suffix(20)
        var excess = next.filter { $0.connectionID == source }.count + incoming.count - 20
        next.removeAll {
            guard excess > 0, $0.connectionID == source else { return false }
            excess -= 1
            return true
        }
        for poke in incoming {
            let message = poke.message.trimmingCharacters(in: .whitespacesAndNewlines)
            next.append(PokeReminder(sender: poke.sender, message: message, connectionID: source,
                                     uid: poke.senderUid, queued: foreground && presentedID == nil))
        }
        update(next)
        return next.last?.id
    }

    // Re-evaluate names and availability when membership or the set of tabs changes.
    func refresh() {
        guard !items.isEmpty else { return }
        update(items)
    }

    private func update(_ reminders: [PokeReminder]) {
        var next = reminders
        if let tabs {
            for tab in tabs.entries {
                let model = tab.model
                let indices = next.indices.filter { next[$0].connectionID == model.notificationConnectionID }
                guard !indices.isEmpty else { continue }
                let recipients = model.pokeRecipients(for: Set(indices.compactMap { next[$0].uid }))
                let label = tabs.label(for: tab)
                let server = tabs.showsConnectionSwitcher
                    ? [label.title, label.subtitle].compactMap { $0 }.joined(separator: " · ") : nil
                for i in indices {
                    next[i].server = server
                    next[i].canReply = next[i].uid.flatMap { recipients[$0] } != nil
                }
            }
        }
        if items != next {
            let retained = Set(next.map(\.id))
            ClientNotifications.withdrawPokes(items.map(\.id).filter { !retained.contains($0) })
            items = next
        }
        if next.isEmpty { presentedID = nil }
    }

    func remove(connectionID: UUID) {
        guard items.contains(where: { $0.connectionID == connectionID }) else { return }
        update(items.filter { $0.connectionID != connectionID })
    }

    func removeBlocked(_ uids: Set<String>) {
        guard !items.isEmpty else { return }
        update(items.filter { $0.uid.map(uids.contains) != true })
    }

    func collapse(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.queued }) else { return }
        items[index].queued = false
    }

    func collapseAll() {
        guard items.contains(where: \.queued) else { return }
        var next = items
        for index in next.indices { next[index].queued = false }
        items = next
    }

    func present(_ id: UUID, highlight: Bool = false) {
        guard items.contains(where: { $0.id == id }) else { return }
        collapseAll()
        highlightedID = highlight ? id : nil
        presentedID = id
    }

    func dismiss(_ id: UUID) {
        update(items.filter { $0.id != id })
    }

    func clear() { update([]) }

    func reply(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }), let tabs,
              let source = tabs.entries.first(where: { $0.model.notificationConnectionID == item.connectionID }),
              let uid = item.uid, let member = source.model.pokeRecipients(for: [uid])[uid],
              let conversation = source.model.openPrivateChat(member) else {
            refresh()
            return
        }
        presentedID = nil
        dismiss(id)
        tabs.select(source)
        source.model.pendingChatNavigation = conversation
    }
}
