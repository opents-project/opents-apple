import Foundation

struct BookmarkFolder: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
}

struct BookmarkFolders: Codable {
    static let storageKey = "serverBookmarkFolders.v1"

    private(set) var entries: [BookmarkFolder] = []
    private var assignments: [UUID: BookmarkFolder.ID] = [:]

    static func saved(from data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func groupedBookmarks(_ bookmarks: [ServerBookmark]) -> [BookmarkFolder.ID?: [ServerBookmark]] {
        let folderIDs = Set(entries.map(\.id))
        return Dictionary(grouping: bookmarks) { bookmark in
            assignments[bookmark.id].flatMap { folderIDs.contains($0) ? $0 : nil }
        }
    }

    mutating func saveName(_ name: String, for folderID: BookmarkFolder.ID?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let folderID {
            guard let index = entries.firstIndex(where: { $0.id == folderID }) else { return }
            entries[index].name = name
        } else {
            entries.append(BookmarkFolder(name: name))
        }
    }

    @discardableResult
    mutating func move(_ bookmarkID: ServerBookmark.ID, to folderID: BookmarkFolder.ID?) -> Bool {
        if let folderID, !entries.contains(where: { $0.id == folderID }) { return false }
        guard assignments[bookmarkID] != folderID else { return false }
        assignments[bookmarkID] = folderID
        return true
    }

    mutating func remove(_ folderID: BookmarkFolder.ID) {
        entries.removeAll { $0.id == folderID }
        assignments = assignments.filter { $0.value != folderID }
    }
}
