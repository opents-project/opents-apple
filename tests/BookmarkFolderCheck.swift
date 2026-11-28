import Foundation

@main
enum BookmarkFolderCheck {
    static func main() throws {
        let original = Data("""
            [
              {"id":"7FD677A4-D271-4DE1-B0A9-081BC0341B41","name":"Legacy","address":"legacy","nickname":"Tester"},
              {"id":"C2C3711D-5680-48EA-B1CF-D4D7EBFAC106","name":"Secure","address":"secure","nickname":"Tester",
               "identity":{"uid":"imported-uid"},"defaultChannel":"Room","hasPasswords":true},
              {"id":"0BF544F0-0C3D-422C-9FCB-DE8D0D0702FA","name":"Newer","address":"newer","nickname":"Tester",
               "identity":{}}
            ]
            """.utf8)
        let bookmarks = ServerBookmark.saved(from: original)
        precondition(bookmarks.map(\.name) == ["Legacy", "Secure", "Newer"])

        var folders = BookmarkFolders.saved(from: Data())
        precondition(folders.groupedBookmarks(bookmarks)[nil] == bookmarks)
        precondition(BookmarkFolders.saved(from: Data("malformed".utf8)).groupedBookmarks(bookmarks)[nil] == bookmarks)
        folders.saveName(" \n ", for: nil)
        precondition(folders.entries.isEmpty)
        folders.saveName(" 日常 ", for: nil)
        folders.saveName("Work", for: nil)
        let daily = folders.entries[0].id
        let work = folders.entries[1].id

        let movedNewer = folders.move(bookmarks[2].id, to: daily)
        let movedLegacy = folders.move(bookmarks[0].id, to: daily)
        let movedSecure = folders.move(bookmarks[1].id, to: work)
        precondition(movedNewer && movedLegacy && movedSecure)
        folders.saveName(" Favorites ", for: daily)
        folders = BookmarkFolders.saved(from: try JSONEncoder().encode(folders))
        precondition(folders.entries.map(\.id) == [daily, work])
        precondition(folders.entries.map(\.name) == ["Favorites", "Work"])
        var groups = folders.groupedBookmarks(bookmarks)
        precondition(groups[nil] == nil)
        precondition(groups[daily] == [bookmarks[0], bookmarks[2]])
        precondition(groups[work] == [bookmarks[1]])
        precondition(groups[daily]?[0].connectionIdentity(fallingBackTo: "current") == "current")
        precondition(groups[daily]?[1].connectionIdentity(fallingBackTo: "current") == nil)
        precondition(groups[work]?[0].connectionIdentity(fallingBackTo: "current") == "imported-uid")

        var updated = bookmarks[1]
        updated.name = "Secure Edited"
        let edited = try ServerBookmark.updatedData(
            for: updated, login: .init(serverPassword: "server", defaultChannel: "Room", channelPassword: "channel"),
            in: original
        ) { passwords, id in
            precondition(id == bookmarks[1].id && passwords.server == "server" && passwords.channel == "channel")
        }
        let editedBookmarks = ServerBookmark.saved(from: edited)
        precondition(folders.groupedBookmarks(editedBookmarks)[work] == [updated])

        let movedOut = folders.move(bookmarks[2].id, to: nil)
        precondition(movedOut && folders.groupedBookmarks(editedBookmarks)[nil] == [bookmarks[2]])
        let movedBetweenFolders = folders.move(bookmarks[1].id, to: daily)
        precondition(movedBetweenFolders && folders.groupedBookmarks(editedBookmarks)[work] == nil)
        folders.remove(daily)
        let staleMove = folders.move(bookmarks[2].id, to: daily)
        precondition(!staleMove)
        folders = BookmarkFolders.saved(from: try JSONEncoder().encode(folders))
        groups = folders.groupedBookmarks(editedBookmarks)
        precondition(folders.entries.map(\.id) == [work] && groups[nil] == editedBookmarks)

        print("PASS: legacy order, folder create/rename/move/delete and reload, bookmark identity and password routing")
    }
}
