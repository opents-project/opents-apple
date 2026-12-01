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

    static func addingConnection(name: String, address: String, nickname: String, identityUID: String?,
                                 login: ConnectionLogin, to data: Data) throws -> Data {
        let bookmark = Self(name: name, address: address, nickname: nickname,
                            identity: .init(uid: identityUID)).normalized
        return try updatedData(for: bookmark, login: login.withoutInvitePrivilegeKey, in: data) {
            try BookmarkPasswordStore().save($0, for: $1)
        }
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

struct BookmarkEdit: Identifiable {
    let bookmark: ServerBookmark
    let login: ConnectionLogin
    var id: UUID { bookmark.id }
}

struct BookmarkConnectionMenuItems: View {
    let connect: (ServerBookmark) -> Void
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(BookmarkFolders.storageKey) private var folderData = Data()

    var body: some View {
        let bookmarks = ServerBookmark.saved(from: bookmarkData)
        let folders = BookmarkFolders.saved(from: folderData)
        let grouped = folders.groupedBookmarks(bookmarks)
        if bookmarks.isEmpty && folders.entries.isEmpty { noBookmarks }
        ForEach(folders.rootEntries(ungrouped: grouped[nil, default: []])) { entry in
            switch entry {
            case .bookmark(let bookmark):
                bookmarkButton(bookmark)
            case .folder(let folder):
                Menu {
                    let members = grouped[folder.id, default: []]
                    if members.isEmpty { noBookmarks }
                    ForEach(members) { bookmarkButton($0) }
                } label: {
                    Text(verbatim: folder.name)
                }
            }
        }
    }

    private var noBookmarks: some View {
        Button("No Bookmarks") {}.disabled(true)
    }

    private func bookmarkButton(_ bookmark: ServerBookmark) -> some View {
        Button { connect(bookmark) } label: { Text(verbatim: bookmark.name) }
    }
}

struct BookmarkSection: View {
    @Binding var address: String
    @Binding var nickname: String
    @Binding var identityUID: String?
    @Binding var login: ConnectionLogin
    var connect: ((ServerBookmark) -> Void)? = nil
    var showsManagementActions = true
    var inSidebar = false
    var selectedBookmarkID: ServerBookmark.ID? = nil
    var activate: ((ServerBookmark) -> Void)? = nil
    var openEditor: ((BookmarkEdit) -> Void)? = nil
    @AppStorage(ServerBookmark.storageKey) private var data = Data()
    @AppStorage(BookmarkFolders.storageKey) private var folderData = Data()
    @State private var editing: BookmarkEdit?
    @State private var expandedFolders: Set<BookmarkFolder.ID> = []
    @State private var editingFolderName = false
    @State private var folderToRename: BookmarkFolder?
    @State private var folderName = ""
    @State private var folderToDelete: BookmarkFolder?
    @State private var failure: String?
    #if os(iOS)
    @Environment(\.editMode) private var editMode
    @State private var sortingFolderID: BookmarkFolder.ID?

    private var sorting: Bool { openEditor != nil && editMode?.wrappedValue.isEditing == true }
    #endif

    private var showsRowOptions: Bool {
        #if os(iOS)
        showsManagementActions && !sorting
        #else
        true
        #endif
    }

    private var bookmarks: [ServerBookmark] {
        ServerBookmark.saved(from: data)
    }

    var body: some View {
        let folders = BookmarkFolders.saved(from: folderData)
        let grouped = folders.groupedBookmarks(bookmarks)
        let root = folders.rootEntries(ungrouped: grouped[nil, default: []])
        Group {
            #if os(iOS)
            if sorting {
                sortingRows(root, grouped: grouped, folders: folders.entries)
            } else {
                bookmarkList(root, grouped: grouped, folders: folders.entries)
            }
            #else
            bookmarkList(root, grouped: grouped, folders: folders.entries)
            #endif
        }
        #if os(iOS)
        .onChange(of: sorting) { _, active in
            sortingFolderID = active && expandedFolders.count == 1 ? expandedFolders.first : nil
        }
        .listSectionSeparator(inSidebar ? .hidden : .automatic)
        #endif
        .sheet(item: $editing) { edit in
            NavigationStack {
                BookmarkEditor(draft: edit.bookmark, login: edit.login)
            }
            #if os(macOS)
            .frame(minWidth: 400, minHeight: 420)
            #endif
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

    private func bookmarkList(_ root: [BookmarkRootEntry], grouped: [BookmarkFolder.ID?: [ServerBookmark]],
                              folders: [BookmarkFolder]) -> some View {
        Section {
            ForEach(root) { entry in
                switch entry {
                case .bookmark(let bookmark):
                    bookmarkRow(bookmark, in: nil, folders: folders)
                case .folder(let folder):
                    folderRow(folder, bookmarks: grouped[folder.id, default: []], folders: folders)
                }
            }
            if showsManagementActions {
                managementButton("Add Bookmark", symbol: "bookmark") {
                    let bookmark = ServerBookmark(name: "", address: address, nickname: nickname,
                                                  identity: .init(uid: identityUID))
                    edit(bookmark, login: login.withoutInvitePrivilegeKey)
                }
                managementButton("New Folder", symbol: "folder") { editFolderName(nil) }
            }
        } header: {
            if openEditor == nil { Text("Bookmarks") }
        }
    }

    #if os(iOS)
    @ViewBuilder private func sortingRows(_ root: [BookmarkRootEntry], grouped: [BookmarkFolder.ID?: [ServerBookmark]],
                                          folders: [BookmarkFolder]) -> some View {
        if let folder = folders.first(where: { $0.id == sortingFolderID }) {
            Section {
                Button("Bookmarks", systemImage: "chevron.left") { sortingFolderID = nil }
                let members = grouped[folder.id, default: []]
                if members.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
                bookmarkRows(members, in: folder.id, folders: folders)
            } header: {
                Text(verbatim: folder.name)
            }
        } else {
            Section {
                ForEach(root) { entry in
                    sortingRow(entry)
                }
                .onMove { source, destination in
                    var ordered = root.map(\.id)
                    ordered.move(fromOffsets: source, toOffset: destination)
                    updateFolders { $0.reorderRoot(ordered) }
                }
            }
        }
    }

    private func sortingRow(_ entry: BookmarkRootEntry) -> some View {
        Button {
            switch entry {
            case .bookmark(let bookmark): editBookmark(bookmark)
            case .folder(let folder): sortingFolderID = folder.id
            }
        } label: {
            HStack {
                switch entry {
                case .bookmark(let bookmark):
                    mobileRowLabel(Text(verbatim: bookmark.name), symbol: "server.rack")
                case .folder(let folder):
                    mobileRowLabel(Text(verbatim: folder.name), symbol: "folder")
                }
                Spacer(minLength: 0)
                if case .folder = entry {
                    mobileChevron
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    #endif

    private func folderRow(_ folder: BookmarkFolder, bookmarks: [ServerBookmark], folders: [BookmarkFolder]) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedFolders.contains(folder.id) },
            set: { if $0 { expandedFolders.insert(folder.id) } else { expandedFolders.remove(folder.id) } }
        )) {
            if bookmarks.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
            bookmarkRows(bookmarks, in: folder.id, folders: folders)
        } label: {
            HStack {
                #if os(iOS)
                mobileRowLabel(Text(verbatim: folder.name), symbol: "folder")
                #else
                Label { Text(verbatim: folder.name) } icon: { Image(systemName: "folder") }
                #endif
                Spacer()
                if showsRowOptions {
                    rowOptions("Folder options") {
                        Button("Rename Folder", systemImage: "pencil") { editFolderName(folder) }
                        Button("Delete Folder", systemImage: "trash", role: .destructive) { folderToDelete = folder }
                    }
                }
            }
        }
        #if os(iOS)
        .listRowSeparator(inSidebar ? .hidden : .automatic)
        #endif
    }

    private func rowOptions<Actions: View>(_ title: LocalizedStringKey,
                                           @ViewBuilder actions: () -> Actions) -> some View {
        Menu(content: actions) {
            Label(title, systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
                #if os(iOS)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                #endif
        }
        #if os(iOS)
        .buttonStyle(.borderless)
        #endif
    }

    #if os(iOS)
    private var mobileChevron: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }

    private func mobileRowLabel(_ title: Text, symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(inSidebar ? .clear : Color.accentColor.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            title
        }
    }
    #endif

    private func managementButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            #if os(iOS)
            mobileRowLabel(Text(title), symbol: symbol)
            #else
            Label(title, systemImage: symbol)
            #endif
        }
    }

    private func bookmarkRows(_ members: [ServerBookmark], in folderID: BookmarkFolder.ID?,
                              folders: [BookmarkFolder]) -> some View {
        ForEach(members) { bookmark in
            bookmarkRow(bookmark, in: folderID, folders: folders)
        }
        .onMove(perform: openEditor == nil ? nil : { source, destination in
            reorderBookmarks(members, from: source, to: destination)
        })
    }

    @ViewBuilder
    private func bookmarkRow(
        _ bookmark: ServerBookmark, in folderID: BookmarkFolder.ID?, folders: [BookmarkFolder]
    ) -> some View {
        if let open = connect ?? (openEditor == nil ? nil : editBookmark) {
            #if os(iOS)
            HStack(spacing: 8) {
                Button { open(bookmark) } label: {
                    mobileRowLabel(Text(verbatim: bookmark.name), symbol: "server.rack")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showsRowOptions {
                    rowOptions("Bookmark options") { bookmarkActions(bookmark, in: folderID, folders: folders) }
                }
                if !sorting {
                    mobileChevron
                        .frame(minWidth: 12, minHeight: 44)
                        .contentShape(Rectangle())
                        .onTapGesture { open(bookmark) }
                }
            }
            .listRowSeparator(inSidebar ? .hidden : .automatic)
            #else
            Button { open(bookmark) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 36, height: 36)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityHidden(true)
                    Text(verbatim: bookmark.name)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selectedBookmarkID == bookmark.id ? .isSelected : [])
            .listRowBackground(RoundedRectangle(cornerRadius: 6)
                .fill(selectedBookmarkID == bookmark.id ? Color.accentColor.opacity(0.18) : .clear))
            .simultaneousGesture(TapGesture(count: 2).onEnded { activate?(bookmark) },
                                 including: activate == nil ? .none : .all)
            .contextMenu { bookmarkActions(bookmark, in: folderID, folders: folders) }
            #endif
        } else {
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
                if showsRowOptions {
                    rowOptions("Bookmark options") {
                        bookmarkActions(bookmark, in: folderID, folders: folders)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bookmarkActions(
        _ bookmark: ServerBookmark, in folderID: BookmarkFolder.ID?, folders: [BookmarkFolder]
    ) -> some View {
        Button("Edit Bookmark", systemImage: "pencil") { editBookmark(bookmark) }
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
    }

    private func editBookmark(_ bookmark: ServerBookmark) {
        perform {
            var draft = bookmark
            if draft.identity == nil { draft.identity = .init(uid: identityUID) }
            edit(draft, login: try bookmark.login(allowMissingPasswords: true))
        }
    }

    private func edit(_ bookmark: ServerBookmark, login: ConnectionLogin) {
        let edit = BookmarkEdit(bookmark: bookmark, login: login)
        if let openEditor {
            openEditor(edit)
        } else {
            editing = edit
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

    private func reorderBookmarks(_ members: [ServerBookmark], from source: IndexSet, to destination: Int) {
        perform {
            var ordered = members
            ordered.move(fromOffsets: source, toOffset: destination)
            let memberIDs = Set(members.map(\.id))
            var next = ordered.makeIterator()
            data = try JSONEncoder().encode(bookmarks.map { memberIDs.contains($0.id) ? next.next() ?? $0 : $0 })
        }
    }

    private func deleteBookmark(_ bookmark: ServerBookmark) {
        perform {
            let encoded = try JSONEncoder().encode(bookmarks.filter { $0.id != bookmark.id })
            var folders = BookmarkFolders.saved(from: folderData)
            folders.removeBookmark(bookmark.id)
            let updatedFolders = try JSONEncoder().encode(folders)
            if bookmark.hasPasswords == true { try BookmarkPasswordStore().remove(bookmark.id) }
            data = encoded
            folderData = updatedFolders
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { failure = error.localizedDescription }
    }
}

struct BookmarkEditor: View {
    @State var draft: ServerBookmark
    @State var login: ConnectionLogin
    @AppStorage(ServerBookmark.storageKey) private var data = Data()
    @State private var managingIdentities = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            TextField("Bookmark name", text: $draft.name)
            ConnectionAddressField(address: $draft.address, nickname: $draft.nickname, login: $login,
                                   usesPrivilegeKey: false)
            TextField("Your nickname", text: $draft.nickname)
            ConnectionLoginFields(login: $login)
            Button("Identities", systemImage: "person.text.rectangle") { managingIdentities = true }
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .navigationTitle("Bookmark")
        .sheet(isPresented: $managingIdentities) {
            IdentityImportView(selectedUID: Binding(
                get: { draft.identity?.uid },
                set: { draft.identity = .init(uid: $0) }
            ))
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(draft.normalized.address.isEmpty || draft.normalized.nickname.isEmpty
                              || ServerInvite.matches(draft.address))
            }
        }
    }

    private func save() {
        do {
            data = try ServerBookmark.updatedData(for: draft.normalized, login: login, in: data) {
                try BookmarkPasswordStore().save($0, for: $1)
            }
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}
