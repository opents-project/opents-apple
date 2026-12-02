import Foundation

struct BookmarkFolder: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
}

enum BookmarkRootEntry: Identifiable {
    enum ID: Hashable, Codable {
        case bookmark(UUID)
        case folder(UUID)
    }

    case bookmark(ServerBookmark)
    case folder(BookmarkFolder)

    var id: ID {
        switch self {
        case .bookmark(let bookmark): .bookmark(bookmark.id)
        case .folder(let folder): .folder(folder.id)
        }
    }
}

struct BookmarkFolders: Codable {
    static let storageKey = "serverBookmarkFolders.v1"

    private(set) var entries: [BookmarkFolder] = []
    private var assignments: [UUID: BookmarkFolder.ID] = [:]
    private var rootOrder: [BookmarkRootEntry.ID]?

    static func saved(from data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func groupedBookmarks(_ bookmarks: [ServerBookmark]) -> [BookmarkFolder.ID?: [ServerBookmark]] {
        let folderIDs = Set(entries.map(\.id))
        return Dictionary(grouping: bookmarks) { bookmark in
            assignments[bookmark.id].flatMap { folderIDs.contains($0) ? $0 : nil }
        }
    }

    func rootEntries(ungrouped: [ServerBookmark]) -> [BookmarkRootEntry] {
        let current = ungrouped.map(BookmarkRootEntry.bookmark) + entries.map(BookmarkRootEntry.folder)
        guard let rootOrder else { return current }
        var remaining = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = rootOrder.compactMap { remaining.removeValue(forKey: $0) }
        return ordered + current.filter { remaining[$0.id] != nil }
    }

    func rootEntries(grouped: [BookmarkFolder.ID?: [ServerBookmark]],
                     showsEmptyGroups: Bool = false) -> [BookmarkRootEntry] {
        let root = rootEntries(ungrouped: grouped[nil, default: []])
        guard !showsEmptyGroups else { return root }
        return root.filter { entry in
            guard case .folder(let folder) = entry else { return true }
            return !grouped[folder.id, default: []].isEmpty
        }
    }

    mutating func reorderRoot(_ order: [BookmarkRootEntry.ID]) {
        rootOrder = order
    }

    mutating func placeInRoot(_ id: BookmarkRootEntry.ID, nextTo anchor: BookmarkRootEntry.ID,
                              after: Bool, ungrouped: [ServerBookmark]) {
        var order = rootEntries(ungrouped: ungrouped).map(\.id).filter { $0 != id }
        guard let index = order.firstIndex(of: anchor) else { return }
        order.insert(id, at: index + (after ? 1 : 0))
        reorderRoot(order)
    }

    mutating func add(_ folder: BookmarkFolder) {
        entries.append(folder)
    }

    mutating func saveName(_ name: String, for folderID: BookmarkFolder.ID?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let folderID {
            guard let index = entries.firstIndex(where: { $0.id == folderID }) else { return }
            entries[index].name = name
        } else {
            add(BookmarkFolder(name: name))
        }
    }

    @discardableResult
    mutating func move(_ bookmarkID: ServerBookmark.ID, to folderID: BookmarkFolder.ID?) -> Bool {
        if let folderID, !entries.contains(where: { $0.id == folderID }) { return false }
        guard assignments[bookmarkID] != folderID else { return false }
        assignments[bookmarkID] = folderID
        if folderID != nil { rootOrder?.removeAll { $0 == .bookmark(bookmarkID) } }
        return true
    }

    mutating func removeBookmark(_ bookmarkID: ServerBookmark.ID) {
        assignments[bookmarkID] = nil
        rootOrder?.removeAll { $0 == .bookmark(bookmarkID) }
    }

    mutating func remove(_ folderID: BookmarkFolder.ID) {
        entries.removeAll { $0.id == folderID }
        assignments = assignments.filter { $0.value != folderID }
        rootOrder?.removeAll { $0 == .folder(folderID) }
    }
}
