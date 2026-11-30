import Security
import SwiftUI

struct ServerBookmark: Identifiable, Codable, Equatable {
    static let storageKey = "serverBookmarks.v1"

    struct Identity: Codable, Equatable {
        var uid: String?
    }

    var id = UUID()
    var name: String
    var address: String
    var nickname: String
    var defaultChannel: String?
    // Legacy bookmarks inherit the current selection. An Identity with a nil UID selects the default.
    var identity: Identity?
    var hasPasswords: Bool?

    func login(allowMissingPasswords: Bool = false) throws -> ConnectionLogin {
        let store = BookmarkPasswordStore()
        let passwords = hasPasswords == true ? try store.load(id) : nil
        if hasPasswords == true && passwords == nil && !allowMissingPasswords {
            throw store.failure(errSecItemNotFound)
        }
        return ConnectionLogin(serverPassword: passwords?.server ?? "", defaultChannel: defaultChannel ?? "",
                               channelPassword: passwords?.channel ?? "")
    }

    func connectionIdentity(fallingBackTo currentUID: String?) -> String? {
        guard let identity else { return currentUID }
        return identity.uid
    }

    static func updatedData(
        for bookmark: Self, login: ConnectionLogin, in data: Data,
        savePasswords: (BookmarkPasswords, UUID) throws -> Void
    ) throws -> Data {
        var result = bookmark
        result.defaultChannel = login.defaultChannel.isEmpty ? nil : login.defaultChannel
        let passwords = BookmarkPasswords(server: login.serverPassword,
                                           channel: result.defaultChannel == nil ? "" : login.channelPassword)
        result.hasPasswords = passwords.isEmpty ? nil : true
        var entries = saved(from: data)
        let hadPasswords: Bool
        if let index = entries.firstIndex(where: { $0.id == result.id }) {
            hadPasswords = entries[index].hasPasswords == true
            entries[index] = result
        } else {
            hadPasswords = false
            entries.append(result)
        }
        let encoded = try JSONEncoder().encode(entries)
        if !passwords.isEmpty || hadPasswords {
            try savePasswords(passwords, result.id)
        }
        return encoded
    }

    static func saved(from data: Data) -> [Self] {
        (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    var normalized: Self {
        var copy = self
        copy.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.name.isEmpty { copy.name = copy.address }
        return copy
    }
}

struct BookmarkSection: View {
    @Binding var address: String
    @Binding var nickname: String
    @Binding var identityUID: String?
    @Binding var login: ConnectionLogin
    @AppStorage(ServerBookmark.storageKey) private var data = Data()
    @AppStorage(BookmarkFolders.storageKey) private var folderData = Data()
    @State private var editing: Edit?
    @State private var expandedFolders: Set<BookmarkFolder.ID> = []
    @State private var editingFolderName = false
    @State private var folderToRename: BookmarkFolder?
    @State private var folderName = ""
    @State private var folderToDelete: BookmarkFolder?
    @State private var failure: String?

    private struct Edit: Identifiable {
        var bookmark: ServerBookmark
        var login: ConnectionLogin
        var id: UUID { bookmark.id }
    }

    private var bookmarks: [ServerBookmark] {
        ServerBookmark.saved(from: data)
    }

    var body: some View {
        let folders = BookmarkFolders.saved(from: folderData)
        let grouped = folders.groupedBookmarks(bookmarks)
        Section("Bookmarks") {
            ForEach(grouped[nil, default: []]) { bookmark in
                bookmarkRow(bookmark, in: nil, folders: folders.entries)
            }
            ForEach(folders.entries) { folder in
                folderRow(folder, bookmarks: grouped[folder.id, default: []], folders: folders.entries)
            }
            Button("Add Bookmark", systemImage: "bookmark.badge.plus") {
                let bookmark = ServerBookmark(name: "", address: address, nickname: nickname,
                                              identity: .init(uid: identityUID))
                editing = Edit(bookmark: bookmark, login: login.withoutInvitePrivilegeKey)
            }
            Button("New Folder", systemImage: "folder.badge.plus") { editFolderName(nil) }
        }
        .sheet(item: $editing) { edit in
            BookmarkEditor(draft: edit.bookmark, login: edit.login) { result, options in
                data = try ServerBookmark.updatedData(for: result, login: options, in: data) {
                    try BookmarkPasswordStore().save($0, for: $1)
                }
                editing = nil
            }
        }
        .alert(folderToRename == nil ? String(localized: "New Folder") : String(localized: "Rename Folder"),
               isPresented: $editingFolderName) {
            TextField("Name", text: $folderName)
            Button("Cancel", role: .cancel) {}
            Button(folderToRename == nil ? String(localized: "Create") : String(localized: "Rename")) {
                updateFolders { $0.saveName(folderName, for: folderToRename?.id) }
            }
            .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Delete Folder?", isPresented: Binding(
            get: { folderToDelete != nil }, set: { if !$0 { folderToDelete = nil } }
        ), presenting: folderToDelete) { folder in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                updateFolders { $0.remove(folder.id) }
                expandedFolders.remove(folder.id)
            }
        } message: { folder in
            Text("Delete “\(folder.name)”? Its bookmarks will move to the main list.")
        }
        .alert("Bookmark", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: failure ?? "")
        }
    }

    private func folderRow(_ folder: BookmarkFolder, bookmarks: [ServerBookmark], folders: [BookmarkFolder]) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedFolders.contains(folder.id) },
            set: { if $0 { expandedFolders.insert(folder.id) } else { expandedFolders.remove(folder.id) } }
        )) {
            if bookmarks.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
            ForEach(bookmarks) { bookmark in
                bookmarkRow(bookmark, in: folder.id, folders: folders)
            }
        } label: {
            HStack {
                Label { Text(verbatim: folder.name) } icon: { Image(systemName: "folder") }
                Spacer()
                Menu {
                    Button("Rename Folder", systemImage: "pencil") { editFolderName(folder) }
                    Button("Delete Folder", systemImage: "trash", role: .destructive) { folderToDelete = folder }
                } label: {
                    Label("Folder options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
            }
        }
    }

    private func bookmarkRow(
        _ bookmark: ServerBookmark, in folderID: BookmarkFolder.ID?, folders: [BookmarkFolder]
    ) -> some View {
        HStack {
            Button {
                perform {
                    let options = try bookmark.login()
                    address = bookmark.address
                    nickname = bookmark.nickname
                    login = options
                    if bookmark.identity != nil {
                        identityUID = bookmark.connectionIdentity(fallingBackTo: identityUID)
                    }
                }
            } label: {
                VStack(alignment: .leading) {
                    Text(verbatim: bookmark.name)
                    Text(verbatim: "\(bookmark.nickname) · \(bookmark.address)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            Spacer()
            Menu {
                Button("Edit Bookmark") {
                    perform {
                        var draft = bookmark
                        if draft.identity == nil { draft.identity = .init(uid: identityUID) }
                        editing = Edit(bookmark: draft, login: try bookmark.login(allowMissingPasswords: true))
                    }
                }
                if !folders.isEmpty {
                    Menu("Move to Folder", systemImage: "folder") {
                        if folderID != nil {
                            Button("Ungrouped") { updateFolders { $0.move(bookmark.id, to: nil) } }
                        }
                        ForEach(folders.filter { $0.id != folderID }) { folder in
                            Button {
                                updateFolders { $0.move(bookmark.id, to: folder.id) }
                                expandedFolders.insert(folder.id)
                            } label: { Text(verbatim: folder.name) }
                        }
                    }
                }
                Button("Delete Bookmark", role: .destructive) { deleteBookmark(bookmark) }
            } label: {
                Label("Bookmark options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
        }
    }

    private func editFolderName(_ folder: BookmarkFolder?) {
        folderToRename = folder
        folderName = folder?.name ?? ""
        editingFolderName = true
    }

    private func updateFolders(_ update: (inout BookmarkFolders) -> Void) {
        perform {
            var folders = BookmarkFolders.saved(from: folderData)
            update(&folders)
            folderData = try JSONEncoder().encode(folders)
        }
    }

    private func deleteBookmark(_ bookmark: ServerBookmark) {
        perform {
            let encoded = try JSONEncoder().encode(bookmarks.filter { $0.id != bookmark.id })
            var folders = BookmarkFolders.saved(from: folderData)
            let updatedFolders = folders.move(bookmark.id, to: nil) ? try JSONEncoder().encode(folders) : nil
            if bookmark.hasPasswords == true { try BookmarkPasswordStore().remove(bookmark.id) }
            data = encoded
            if let updatedFolders { folderData = updatedFolders }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { failure = error.localizedDescription }
    }
}

private struct BookmarkEditor: View {
    @State var draft: ServerBookmark
    @State var login: ConnectionLogin
    let save: (ServerBookmark, ConnectionLogin) throws -> Void
    @State private var managingIdentities = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Bookmark name", text: $draft.name)
                ConnectionAddressField(address: $draft.address, nickname: $draft.nickname, login: $login,
                                       usesPrivilegeKey: false)
                TextField("Your nickname", text: $draft.nickname)
                ConnectionLoginFields(login: $login)
                Button("Identities", systemImage: "person.text.rectangle") { managingIdentities = true }
                    .sheet(isPresented: $managingIdentities) {
                        IdentityImportView(selectedUID: Binding(
                            get: { draft.identity?.uid },
                            set: { draft.identity = .init(uid: $0) }
                        ))
                    }
                if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle("Bookmark")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do { try save(draft.normalized, login) }
                        catch { failure = error.localizedDescription }
                    }
                    .disabled(draft.normalized.address.isEmpty || draft.normalized.nickname.isEmpty
                              || ServerInvite.matches(draft.address))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 420)
        #endif
    }
}
