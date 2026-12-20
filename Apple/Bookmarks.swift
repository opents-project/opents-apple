import Security
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct ServerBookmark: Identifiable, Codable, Equatable {
    static let storageKey = "serverBookmarks.v1"

    struct Identity: Codable, Equatable {
        var uid: String?
    }

    var id = UUID()
    var name: String
    var address: String
    var nickname: String
    var defaultRoom: String?
    // Legacy bookmarks inherit the current selection. An Identity with a nil UID selects the default.
    var identity: Identity?
    var hasPasswords: Bool?

    func login(allowMissingPasswords: Bool = false) throws -> ConnectionLogin {
        let store = BookmarkPasswordStore()
        let passwords = hasPasswords == true ? try store.load(id) : nil
        if hasPasswords == true && passwords == nil && !allowMissingPasswords {
            throw store.failure(errSecItemNotFound)
        }
        return ConnectionLogin(serverPassword: passwords?.server ?? "", defaultRoom: defaultRoom ?? "",
                               roomPassword: passwords?.room ?? "")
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
        result.defaultRoom = login.defaultRoom.isEmpty ? nil : login.defaultRoom
        let passwords = BookmarkPasswords(server: login.serverPassword,
                                           room: result.defaultRoom == nil ? "" : login.roomPassword)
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

struct BookmarkSummary {
    let name: String?
    let address: String?
    let nickname: String

    init(_ bookmark: ServerBookmark) {
        let storedName = bookmark.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedAddress = bookmark.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = Self.displayEndpoint(storedAddress)
        if storedName.isEmpty || storedName == storedAddress {
            name = endpoint
        } else if ServerInvite.matches(storedName) {
            name = ServerInvite(storedName)?.address ?? endpoint
        } else {
            name = storedName
        }
        address = endpoint == name ? nil : endpoint
        nickname = bookmark.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var subtitle: String {
        [address, nickname.isEmpty ? nil : nickname].compactMap { $0 }.joined(separator: " · ")
    }

    private static func displayEndpoint(_ address: String) -> String? {
        if ServerInvite.matches(address) { return ServerInvite(address)?.address }
        let endpoint = address.prefix { !"?#".contains($0) }
        guard !endpoint.isEmpty, !endpoint.contains("@"), !endpoint.contains("/") else { return nil }
        return String(endpoint)
    }
}

#if os(iOS)
enum MobileBookmarkRowLayout {
    static let iconWidth: CGFloat = 36
    static let iconSpacing: CGFloat = 12
}
#endif

struct BookmarkRowLabel: View {
    let bookmark: ServerBookmark
    var inSidebar = false

    var body: some View {
        #if os(iOS)
        let spacing = MobileBookmarkRowLayout.iconSpacing
        #else
        let spacing: CGFloat = 10
        #endif
        HStack(spacing: spacing) {
            Image(systemName: "bookmark")
                #if os(iOS)
                .foregroundStyle(Color.accentColor)
                .frame(width: MobileBookmarkRowLayout.iconWidth)
                #else
                .foregroundStyle(.secondary)
                #endif
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                #if os(macOS)
                if inSidebar {
                    let summary = BookmarkSummary(bookmark)
                    Group {
                        if let name = summary.name { Text(verbatim: name) } else { Text("Bookmark") }
                    }
                    .lineLimit(1)
                    if !summary.subtitle.isEmpty { subtitle(summary.subtitle) }
                } else {
                    Text(verbatim: bookmark.name)
                    subtitle("\(bookmark.address) · \(bookmark.nickname)")
                }
                #else
                let summary = BookmarkSummary(bookmark)
                Group {
                    if let name = summary.name { Text(verbatim: name) } else { Text("Bookmark") }
                }
                .font(.body.weight(.medium))
                .lineLimit(1)
                let room = bookmark.defaultRoom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let details = [summary.nickname, room].filter { !$0.isEmpty && $0 != summary.name }
                if !details.isEmpty { subtitle(details.joined(separator: " · ")) }
                if let address = summary.address, !details.contains(address) {
                    Text(verbatim: address)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                #endif
            }
            Spacer(minLength: 0)
        }
    }

    private func subtitle(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(.secondary)
            #if os(iOS)
            .lineLimit(inSidebar && UIDevice.current.userInterfaceIdiom == .pad ? 2 : 1)
            .fixedSize(horizontal: false, vertical: true)
            #else
            .lineLimit(1)
            #endif
    }
}

struct BookmarkEdit: Identifiable, Equatable {
    let bookmark: ServerBookmark
    let login: ConnectionLogin
    var id: UUID { bookmark.id }
}

struct BookmarkManager: View {
    @ObservedObject var model: ServerModel
    @Environment(\.dismiss) private var dismiss
    @State private var edit: BookmarkEdit?
    #if os(iOS)
    @State private var hasChanges = false
    @State private var pendingEdit: BookmarkEdit?
    #endif

    var body: some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            tabletManager.mobileManagementPage()
        } else {
            stackedManager
        }
        #else
        stackedManager
        #endif
    }

    #if os(iOS)
    private var tabletManager: some View {
        GeometryReader { geometry in
            let tiled = geometry.size.width >= 680
            // Keep the editor at the same structural position when the window changes width.
            HStack(spacing: 0) {
                if tiled || edit == nil {
                    NavigationStack {
                        List {
                            BookmarkSection(address: $model.address, nickname: $model.nickname,
                                            identityUID: $model.selectedIdentityUID, login: $model.login,
                                            inSidebar: tiled, editingID: edit?.id, openEditor: selectBookmark)
                        }
                        .listStyle(.insetGrouped)
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationTitle("Manage bookmarks")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { dismiss() }.disabled(hasChanges)
                            }
                        }
                    }
                    .frame(width: tiled ? min(400, max(310, geometry.size.width * 0.4)) : nil)
                }
                if tiled { Divider() }
                if let edit {
                    NavigationStack {
                        BookmarkEditor(draft: edit.bookmark, login: edit.login, onFinish: {
                            hasChanges = false
                            self.edit = nil
                        }, changes: { hasChanges = $0 })
                        .navigationBarTitleDisplayMode(.inline)
                    }
                    .id(edit.id)
                } else if tiled {
                    ContentUnavailableView("Edit Bookmark", systemImage: "bookmark")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .interactiveDismissDisabled(hasChanges)
        .alert("Discard unsaved bookmark changes?", isPresented: Binding(
            get: { pendingEdit != nil }, set: { if !$0 { pendingEdit = nil } }
        ), presenting: pendingEdit) { next in
            Button("Discard", role: .destructive) {
                hasChanges = false
                edit = next
            }
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private func selectBookmark(_ next: BookmarkEdit) {
        guard next.id != edit?.id else { return }
        if hasChanges { pendingEdit = next } else { edit = next }
    }
    #endif

    private var stackedManager: some View {
        NavigationStack {
            #if os(macOS)
            section
                .listStyle(.inset)
                .navigationTitle("Manage bookmarks")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                }
                .sheet(item: $edit) { edit in
                    NavigationStack { BookmarkEditor(draft: edit.bookmark, login: edit.login) }
                        .frame(minWidth: 430, idealWidth: 500, minHeight: 420, idealHeight: 500)
                }
            #else
            List { section }
                .listStyle(.insetGrouped)
                .navigationBarTitleDisplayMode(.inline)
                .navigationTitle("Manage bookmarks")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
                .navigationDestination(isPresented: Binding(
                    get: { edit != nil }, set: { if !$0 { edit = nil } }
                )) {
                    if let edit {
                        BookmarkEditor(draft: edit.bookmark, login: edit.login)
                            .navigationBarBackButtonHidden()
                    }
                }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 410, idealWidth: 520, minHeight: 340, idealHeight: 440)
        #endif
    }

    private var section: some View {
        BookmarkSection(address: $model.address, nickname: $model.nickname,
                        identityUID: $model.selectedIdentityUID, login: $model.login, openEditor: { edit = $0 })
    }
}

struct BookmarkConnectionMenuItems: View {
    let connect: (ServerBookmark) -> Void
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(BookmarkFolders.storageKey) private var folderData = Data()

    var body: some View {
        let bookmarks = ServerBookmark.saved(from: bookmarkData)
        let folders = BookmarkFolders.saved(from: folderData)
        let grouped = folders.groupedBookmarks(bookmarks)
        if bookmarks.isEmpty { noBookmarks }
        ForEach(folders.rootEntries(grouped: grouped)) { entry in
            switch entry {
            case .bookmark(let bookmark):
                bookmarkButton(bookmark)
            case .folder(let folder):
                Menu {
                    ForEach(grouped[folder.id, default: []]) { bookmarkButton($0) }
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

private struct BookmarkOrder {
    let ids: [BookmarkRootEntry.ID]
    let move: (IndexSet, Int) -> Void
}

#if os(iOS)
private enum BookmarkDropTarget: Equatable {
    case reorder(BookmarkRootEntry.ID, after: Bool)
    case folder(BookmarkFolder.ID)
    case root(BookmarkRootEntry.ID, after: Bool)
}

private struct BookmarkDragRow: Equatable {
    let frame: CGRect
    let folderID: BookmarkFolder.ID?
}

private struct BookmarkDragPreview {
    let source: BookmarkRootEntry.ID
    let rows: [BookmarkRootEntry.ID: BookmarkDragRow]
    let emptyGroups: [BookmarkFolder.ID: CGRect]
    var target: BookmarkDropTarget?
}

private struct BookmarkReorderHandle: View {
    let drag: (CGPoint?, Bool) -> Void
    let adjust: (AccessibilityAdjustmentDirection) -> Void
    @GestureState private var dragging = false

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .foregroundStyle(.secondary)
            .frame(width: 36, height: 44)
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { drag($0.location, false) }
                .onEnded { drag($0.location, true) })
            .onChange(of: dragging) { _, active in if !active { drag(nil, false) } }
            .accessibilityElement()
            .accessibilityLabel("Reorder")
            .accessibilityAdjustableAction(adjust)
    }
}
#endif

#if os(macOS)
private struct BookmarkDropPosition: Equatable {
    let id: BookmarkRootEntry.ID
    let after: Bool
}

private struct BookmarkDragHandle: NSViewRepresentable {
    let drag: (CGPoint?, Bool) -> Void

    func makeNSView(context: Context) -> Handle { Handle() }

    func updateNSView(_ view: Handle, context: Context) {
        view.drag = drag
    }

    final class Handle: NSView {
        var drag: ((CGPoint?, Bool) -> Void)?
        private var start: CGPoint?

        override var isFlipped: Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            start = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            if let start { drag?(offset(for: event, from: start), false) }
        }

        override func mouseUp(with event: NSEvent) {
            guard let start else { return }
            self.start = nil
            drag?(offset(for: event, from: start), true)
        }

        private func offset(for event: NSEvent, from start: CGPoint) -> CGPoint? {
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return nil }
            let local = convert(point, from: nil)
            return CGPoint(x: local.x - bounds.maxX, y: local.y - bounds.midY)
        }
    }
}
#endif

struct BookmarkSection: View {
    @Binding var address: String
    @Binding var nickname: String
    @Binding var identityUID: String?
    @Binding var login: ConnectionLogin
    var connect: ((ServerBookmark) -> Void)? = nil
    var showsManagementActions = true
    var inSidebar = false
    #if os(macOS)
    var selection: Binding<ServerBookmark.ID?>? = nil
    @State private var managedID: ServerBookmark.ID?
    #else
    var editingID: ServerBookmark.ID? = nil
    #endif
    var openEditor: ((BookmarkEdit) -> Void)? = nil
    @AppStorage(ServerBookmark.storageKey) private var data = Data()
    @AppStorage(BookmarkFolders.storageKey) private var folderData = Data()
    @State private var editing: BookmarkEdit?
    @State private var editingFolderName = false
    @State private var folderToRename: BookmarkFolder?
    @State private var folderName = ""
    @State private var folderToDelete: BookmarkFolder?
    @State private var failure: String?
    private var managesOrder: Bool { connect == nil && openEditor != nil }
    #if os(iOS)
    @State private var dragRows: [BookmarkRootEntry.ID: BookmarkDragRow] = [:]
    @State private var emptyGroupFrames: [BookmarkFolder.ID: CGRect] = [:]
    @State private var dragPreview: BookmarkDragPreview?
    private static let managementInsets = EdgeInsets(top: 15, leading: 20, bottom: 15, trailing: 20)
    #elseif os(macOS)
    @State private var orderFrames: [BookmarkRootEntry.ID: CGRect] = [:]
    @State private var dropPosition: BookmarkDropPosition?
    #endif

    private var showsRowOptions: Bool {
        #if os(iOS)
        showsManagementActions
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
        let root = folders.rootEntries(grouped: grouped, showsEmptyGroups: managesOrder)
        bookmarkList(root, grouped: grouped, folders: folders.entries)
        #if os(iOS)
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
        .alert(folderToRename == nil ? String(localized: "New Group") : String(localized: "Rename Group"),
               isPresented: $editingFolderName) {
            TextField("Name", text: $folderName)
            Button("Cancel", role: .cancel) {}
            Button(folderToRename == nil ? String(localized: "Create") : String(localized: "Rename")) {
                updateFolders { $0.saveName(folderName, for: folderToRename?.id) }
            }
            .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Delete Group?", isPresented: Binding(
            get: { folderToDelete != nil }, set: { if !$0 { folderToDelete = nil } }
        ), presenting: folderToDelete) { folder in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                updateFolders { $0.remove(folder.id) }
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

    @ViewBuilder private func bookmarkList(_ root: [BookmarkRootEntry],
                                           grouped: [BookmarkFolder.ID?: [ServerBookmark]],
                                           folders: [BookmarkFolder]) -> some View {
        let order = BookmarkOrder(ids: root.map(\.id)) { source, destination in
            reorderRoot(root, from: source, to: destination)
        }
        #if os(macOS)
        if inSidebar || managesOrder {
            let selected = selection ?? $managedID
            List(selection: selected) {
                rootRows(root, grouped: grouped, folders: folders, order: order)
            }
            .overlay {
                if root.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bookmark").font(.title2).accessibilityHidden(true)
                        Text("No Bookmarks").font(.callout)
                    }
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
                }
            }
            .contextMenu(forSelectionType: ServerBookmark.ID.self) { ids in
                if let bookmark = bookmarks.first(where: { ids.contains($0.id) }) {
                    let folder = folders.first { folder in
                        grouped[folder.id, default: []].contains { $0.id == bookmark.id }
                    }
                    if let connect {
                        Button("Connect", systemImage: "server.rack") { connect(bookmark) }
                        Divider()
                    }
                    bookmarkActions(bookmark, in: folder?.id, folders: folders)
                } else {
                    managementActions
                }
            } primaryAction: { ids in
                if let bookmark = bookmarks.first(where: { ids.contains($0.id) }) {
                    (connect ?? editBookmark)(bookmark)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if managesOrder { managementBar }
            }
        } else {
            rootRows(root, grouped: grouped, folders: folders, order: order)
            if showsManagementActions { Section { managementActions } }
        }
        #else
        rootRows(root, grouped: grouped, folders: folders, order: order)
        if showsManagementActions {
            if root.isEmpty && managesOrder {
                ContentUnavailableView {
                    Label("No Bookmarks", systemImage: "bookmark")
                } description: {
                    Text("Your saved servers will appear here.")
                } actions: {
                    Button("Add Bookmark", systemImage: "plus", action: addBookmark)
                        .buttonStyle(.borderedProminent)
                }
                .fixedSize(horizontal: false, vertical: true)
                .listRowBackground(Color.clear)
                Section { managementButton("New Group", symbol: "folder") { editFolderName(nil) } }
            } else {
                Section { managementActions }
            }
        }
        #endif
    }

    #if os(macOS)
    private var managementBar: some View {
        let selected = bookmarks.first { $0.id == managedID }
        return VStack(spacing: 0) {
            Divider()
            HStack {
                managementActions
                Spacer()
                Button("Edit Bookmark") {
                    if let selected { editBookmark(selected) }
                }
                .disabled(selected == nil)
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
    }
    #endif

    private func rootRows(_ root: [BookmarkRootEntry], grouped: [BookmarkFolder.ID?: [ServerBookmark]],
                          folders: [BookmarkFolder], order: BookmarkOrder) -> some View {
        ForEach(displayedOrder(root, order: order)) { entry in
            switch entry {
            case .bookmark(let bookmark):
                bookmarkRow(bookmark, in: nil, folders: folders, order: order)
            case .folder(let folder):
                folderRow(folder, bookmarks: grouped[folder.id, default: []], folders: folders, order: order)
            }
        }
    }

    private func addBookmark() {
        let bookmark = ServerBookmark(name: "", address: address, nickname: nickname,
                                      identity: .init(uid: identityUID))
        edit(bookmark, login: login.withoutInvitePrivilegeKey)
    }

    @ViewBuilder private var managementActions: some View {
        managementButton("Add Bookmark", symbol: "bookmark", action: addBookmark)
        managementButton("New Group", symbol: "folder") { editFolderName(nil) }
    }

    private func folderRow(_ folder: BookmarkFolder, bookmarks: [ServerBookmark], folders: [BookmarkFolder],
                           order: BookmarkOrder) -> some View {
        Section {
            if bookmarks.isEmpty {
                Text("Empty group")
                    #if os(macOS)
                    .selectionDisabled()
                    #endif
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(iOS)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                        emptyGroupFrames[folder.id] = frame
                    }
                    .onDisappear { emptyGroupFrames[folder.id] = nil }
                    #endif
            }
            bookmarkRows(bookmarks, in: folder.id, folders: folders)
        } header: {
            folderHeader(folder, order: order)
        }
    }

    private func folderHeader(_ folder: BookmarkFolder, order: BookmarkOrder) -> some View {
        orderableRow(.folder(folder.id), order: order) {
            HStack(spacing: 8) {
                Label {
                    #if os(iOS)
                    dragPreview?.target == .folder(folder.id)
                        ? Text("Move into group \(folder.name)") : Text(verbatim: folder.name)
                    #else
                    Text(verbatim: folder.name)
                    #endif
                } icon: {
                    #if os(iOS)
                    Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
                    #else
                    Image(systemName: "folder")
                    #endif
                }
                .lineLimit(1)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                if showsManagementActions { folderOptions(folder) }
            }
            #if os(macOS)
            .contextMenu { if !showsManagementActions { folderActions(folder) } }
            #endif
        }
        .textCase(nil)
    }

    private func folderOptions(_ folder: BookmarkFolder) -> some View {
        rowOptions("Group options") { folderActions(folder) }
    }

    @ViewBuilder private func folderActions(_ folder: BookmarkFolder) -> some View {
        Button("Rename Group", systemImage: "pencil") { editFolderName(folder) }
        Button("Delete Group", systemImage: "trash", role: .destructive) { folderToDelete = folder }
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
    private func mobileRowLabel(_ title: Text, symbol: String) -> some View {
        HStack(spacing: MobileBookmarkRowLayout.iconSpacing) {
            Image(systemName: symbol)
                .foregroundStyle(Color.accentColor)
                .frame(width: MobileBookmarkRowLayout.iconWidth, height: MobileBookmarkRowLayout.iconWidth)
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
        #if os(iOS)
        .listRowInsets(Self.managementInsets)
        #endif
    }

    private func bookmarkRows(_ members: [ServerBookmark], in folderID: BookmarkFolder.ID?,
                              folders: [BookmarkFolder]) -> some View {
        let order = BookmarkOrder(ids: members.map { .bookmark($0.id) }) { source, destination in
            reorderBookmarks(members, from: source, to: destination)
        }
        return ForEach(displayedOrder(members, order: order)) { bookmark in
            bookmarkRow(bookmark, in: folderID, folders: folders, order: order)
        }
    }

    @ViewBuilder
    private func bookmarkRow(
        _ bookmark: ServerBookmark, in folderID: BookmarkFolder.ID?, folders: [BookmarkFolder], order: BookmarkOrder
    ) -> some View {
        if connect != nil || openEditor != nil {
            #if os(iOS)
            let label = BookmarkRowLabel(bookmark: bookmark, inSidebar: inSidebar)
                .padding(.leading, folderID == nil || inSidebar ? 0 : 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            orderableRow(.bookmark(bookmark.id), order: order, folderID: folderID) {
                HStack(spacing: 8) {
                    if let connect {
                        Button { connect(bookmark) } label: { label.contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                    } else if managesOrder {
                        Button { editBookmark(bookmark) } label: { label.contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                    } else {
                        label
                    }
                    if showsRowOptions {
                        rowOptions("Bookmark options") { bookmarkActions(bookmark) }
                    }
                }
            }
            .listRowBackground(editingID == bookmark.id ? Color.accentColor.opacity(0.14) : nil)
            .listRowSeparator(inSidebar ? .hidden : .automatic)
            .contextMenu {
                if connect != nil && !showsManagementActions {
                    bookmarkActions(bookmark)
                }
            }
            #else
            orderableRow(.bookmark(bookmark.id), order: order) {
                BookmarkRowLabel(bookmark: bookmark, inSidebar: true)
                    .contentShape(Rectangle())
            }
            .tag(bookmark.id)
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
                    BookmarkRowLabel(bookmark: bookmark)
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
    private func orderableRow<Content: View>(_ id: BookmarkRootEntry.ID, order: BookmarkOrder,
                                             folderID: BookmarkFolder.ID? = nil,
                                             @ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        if managesOrder, order.ids.count > 1 {
            HStack {
                content()
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .overlay {
                        BookmarkDragHandle { offset, ended in
                            updateBookmarkDrop(from: id, offset: offset, ended: ended, order: order)
                        }
                    }
                    .help("Reorder")
                    .accessibilityHidden(true)
            }
            .overlay(alignment: dropPosition?.after == true ? .bottom : .top) {
                if dropPosition?.id == id {
                    Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { orderFrames[id] = $0 }
            .onDisappear { orderFrames[id] = nil }
        } else {
            content()
        }
        #else
        if managesOrder {
            HStack(spacing: 4) {
                content()
                BookmarkReorderHandle { point, ended in
                    updateMobileDrop(from: id, folderID: folderID, point: point, ended: ended, order: order)
                } adjust: { direction in
                    adjustBookmark(id, direction: direction, order: order)
                }
            }
            .background {
                Color.accentColor.opacity(mobileDragHighlight(id))
                    .padding(.horizontal, -Self.managementInsets.leading)
                    .padding(.vertical, -Self.managementInsets.top)
            }
            .listRowInsets(Self.managementInsets)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                dragRows[id] = BookmarkDragRow(frame: frame, folderID: folderID)
            }
            .onDisappear { dragRows[id] = nil }
        } else {
            content()
        }
        #endif
    }

    private func displayedOrder<Entry>(_ entries: [Entry], order: BookmarkOrder) -> [Entry] {
        #if os(iOS)
        if let preview = dragPreview,
           let move = reorderOffsets(from: preview.source, to: preview.target, order: order) {
            var displayed = entries
            displayed.move(fromOffsets: move.source, toOffset: move.destination)
            return displayed
        }
        #endif
        return entries
    }

    #if os(iOS)
    private func mobileDragHighlight(_ id: BookmarkRootEntry.ID) -> Double {
        if case .folder(let folder) = id, dragPreview?.target == .folder(folder) { return 0.16 }
        if case .root(let target, _) = dragPreview?.target, target == id { return 0.16 }
        return dragPreview?.source == id ? 0.08 : 0
    }

    private func updateMobileDrop(from id: BookmarkRootEntry.ID, folderID: BookmarkFolder.ID?,
                                  point: CGPoint?, ended: Bool, order: BookmarkOrder) {
        guard dragPreview?.source == id || (!ended && dragPreview == nil && point != nil) else { return }
        // Keep the hit areas fixed while the rows move out of the way.
        var preview = dragPreview ?? BookmarkDragPreview(source: id, rows: dragRows, emptyGroups: emptyGroupFrames)
        let target = point.flatMap { mobileTarget(at: $0, preview: preview, folderID: folderID, order: order) }
        if ended || point == nil {
            withAnimation(.smooth(duration: 0.22)) {
                dragPreview = nil
                if ended {
                    if let move = reorderOffsets(from: id, to: target, order: order) {
                        order.move(move.source, move.destination)
                    } else if case .bookmark(let bookmark) = id {
                        switch target {
                        case .folder(let folder): moveBookmark(bookmark, to: folder)
                        case .root(let anchor, let after): moveBookmarkToRoot(bookmark, nextTo: anchor, after: after)
                        default: break
                        }
                    }
                }
            }
        } else if dragPreview == nil || preview.target != target {
            preview.target = target
            withAnimation(.smooth(duration: 0.22)) { dragPreview = preview }
        }
    }

    private func reorderOffsets(from source: BookmarkRootEntry.ID, to target: BookmarkDropTarget?,
                                order: BookmarkOrder) -> (source: IndexSet, destination: Int)? {
        guard case .reorder(let row, let after) = target,
              let start = order.ids.firstIndex(of: source), let end = order.ids.firstIndex(of: row) else { return nil }
        return (IndexSet(integer: start), end + (after ? 1 : 0))
    }

    private func mobileTarget(at point: CGPoint, preview: BookmarkDragPreview,
                              folderID: BookmarkFolder.ID?, order: BookmarkOrder) -> BookmarkDropTarget? {
        if case .bookmark = preview.source,
           let group = preview.emptyGroups.first(where: {
               $0.key != folderID && $0.value.insetBy(dx: -16, dy: -12).contains(point)
           }) {
            return .folder(group.key)
        }
        for (id, row) in preview.rows where row.frame.insetBy(dx: -16, dy: 0).contains(point) {
            guard id != preview.source else { return nil }
            let after = point.y >= row.frame.midY
            if case .bookmark = preview.source, case .folder(let folder) = id,
               abs(point.y - row.frame.midY) < row.frame.height / 4 {
                return folder == folderID ? nil : .folder(folder)
            }
            if order.ids.contains(id) { return .reorder(id, after: after) }
            if folderID != nil, row.folderID == nil { return .root(id, after: after) }
            return nil
        }

        let rootRows = preview.rows.filter {
            $0.value.folderID == nil && $0.value.frame.minX - 16 <= point.x && point.x <= $0.value.frame.maxX + 16
        }
        if let first = rootRows.min(by: { $0.value.frame.minY < $1.value.frame.minY }),
           point.y < first.value.frame.minY {
            return edgeDrop(first.key, after: false, source: preview.source, folderID: folderID)
        }
        if let last = rootRows.max(by: { $0.value.frame.maxY < $1.value.frame.maxY }),
           !preview.rows.values.contains(where: { $0.frame.maxY >= point.y }) {
            return edgeDrop(last.key, after: true, source: preview.source, folderID: folderID)
        }

        let adjacent = rootRows.filter {
            $0.key != preview.source && $0.value.frame.minY - 24 <= point.y && point.y <= $0.value.frame.maxY + 24
        }.min { abs($0.value.frame.midY - point.y) < abs($1.value.frame.midY - point.y) }
        return adjacent.flatMap { edgeDrop($0.key, after: point.y >= $0.value.frame.midY,
                                          source: preview.source, folderID: folderID) }
    }

    private func edgeDrop(_ anchor: BookmarkRootEntry.ID, after: Bool, source: BookmarkRootEntry.ID,
                          folderID: BookmarkFolder.ID?) -> BookmarkDropTarget? {
        guard anchor != source else { return nil }
        return folderID == nil ? .reorder(anchor, after: after) : .root(anchor, after: after)
    }

    private func moveBookmarkToRoot(_ id: ServerBookmark.ID, nextTo anchor: BookmarkRootEntry.ID, after: Bool) {
        updateFolders { folders in
            let ungrouped = folders.groupedBookmarks(bookmarks)[nil, default: []]
            guard folders.rootEntries(ungrouped: ungrouped).contains(where: { $0.id == anchor }),
                  folders.move(id, to: nil) else { return }
            folders.placeInRoot(.bookmark(id), nextTo: anchor, after: after, ungrouped: ungrouped)
        }
    }

    private func adjustBookmark(_ id: BookmarkRootEntry.ID, direction: AccessibilityAdjustmentDirection,
                                order: BookmarkOrder) {
        guard let index = order.ids.firstIndex(of: id) else { return }
        switch direction {
        case .increment where index + 1 < order.ids.count:
            order.move(IndexSet(integer: index), index + 2)
        case .decrement where index > 0:
            order.move(IndexSet(integer: index), index - 1)
        default: break
        }
    }
    #endif

    #if os(macOS)
    private func updateBookmarkDrop(from id: BookmarkRootEntry.ID, offset: CGPoint?, ended: Bool,
                                    order: BookmarkOrder) {
        guard let frame = orderFrames[id], let offset else {
            dropPosition = nil
            return
        }
        let point = CGPoint(x: frame.maxX + offset.x, y: frame.midY + offset.y)
        let target = bookmarkDrop(at: point, source: id, order: order)
        dropPosition = ended ? nil : target
        if ended, let target,
           let source = order.ids.firstIndex(of: id),
           let destination = order.ids.firstIndex(of: target.id) {
            order.move(IndexSet(integer: source), destination + (target.after ? 1 : 0))
        }
    }

    private func bookmarkDrop(at point: CGPoint, source: BookmarkRootEntry.ID,
                              order: BookmarkOrder) -> BookmarkDropPosition? {
        for id in order.ids where id != source {
            if let frame = orderFrames[id], frame.contains(point) {
                return BookmarkDropPosition(id: id, after: point.y >= frame.midY)
            }
        }
        return nil
    }
    #endif

    @ViewBuilder
    private func bookmarkActions(
        _ bookmark: ServerBookmark, in folderID: BookmarkFolder.ID? = nil, folders: [BookmarkFolder] = []
    ) -> some View {
        Button("Edit Bookmark", systemImage: "pencil") { editBookmark(bookmark) }
        Button("Copy Bookmark", systemImage: "plus.square.on.square") { copyBookmark(bookmark.id) }
        #if os(macOS)
        if !folders.isEmpty {
            Menu("Move to Group", systemImage: "folder") {
                if folderID != nil {
                    Button("Ungrouped") { updateFolders { $0.move(bookmark.id, to: nil) } }
                }
                ForEach(folders.filter { $0.id != folderID }) { folder in
                    Button { moveBookmark(bookmark.id, to: folder.id) } label: { Text(verbatim: folder.name) }
                }
            }
        }
        #endif
        Button("Delete Bookmark", role: .destructive) { deleteBookmark(bookmark) }
            #if os(iOS)
            .disabled(editingID == bookmark.id)
            #endif
    }

    private func moveBookmark(_ bookmark: ServerBookmark.ID, to folder: BookmarkFolder.ID) {
        updateFolders { $0.move(bookmark, to: folder) }
    }

    private func copyBookmark(_ id: ServerBookmark.ID) {
        perform {
            var entries = bookmarks
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
            var copy = entries[index]
            copy.id = UUID()
            copy.name = String(localized: "\(copy.name) Copy")
            entries.insert(copy, at: index + 1)

            var folders = BookmarkFolders.saved(from: folderData)
            let groups = folders.groupedBookmarks(bookmarks)
            if let folder = folders.entries.first(where: { groups[$0.id]?.contains(where: { $0.id == id }) == true }) {
                folders.move(copy.id, to: folder.id)
            } else {
                folders.placeInRoot(.bookmark(copy.id), nextTo: .bookmark(id), after: true,
                                    ungrouped: groups[nil, default: []])
            }
            let copiedBookmarks = try JSONEncoder().encode(entries)
            let copiedFolders = try JSONEncoder().encode(folders)
            if copy.hasPasswords == true {
                let store = BookmarkPasswordStore()
                guard let passwords = try store.load(id) else { throw store.failure(errSecItemNotFound) }
                try store.save(passwords, for: copy.id)
            }
            data = copiedBookmarks
            folderData = copiedFolders
        }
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

    private func reorderRoot(_ root: [BookmarkRootEntry], from source: IndexSet, to destination: Int) {
        var ordered = root.map(\.id)
        ordered.move(fromOffsets: source, toOffset: destination)
        updateFolders { $0.reorderRoot(ordered) }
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
    private let original: BookmarkEdit
    @State private var draft: ServerBookmark
    @State private var login: ConnectionLogin
    @AppStorage(ServerBookmark.storageKey) private var data = Data()
    @State private var managingIdentities = false
    @State private var failure: String?
    @State private var confirmingDiscard = false
    @Environment(\.dismiss) private var dismiss

    private let onFinish: (() -> Void)?
    private let changes: ((Bool) -> Void)?

    init(draft: ServerBookmark, login: ConnectionLogin, onFinish: (() -> Void)? = nil,
         changes: ((Bool) -> Void)? = nil) {
        self.onFinish = onFinish
        self.changes = changes
        original = BookmarkEdit(bookmark: draft, login: login)
        _draft = State(initialValue: draft)
        _login = State(initialValue: login)
    }

    private func finish() {
        if let onFinish { onFinish() } else { dismiss() }
    }

    private var hasChanges: Bool {
        BookmarkEdit(bookmark: draft, login: login) != original
    }

    var body: some View {
        if let changes {
            editor.onChange(of: hasChanges) { _, changed in changes(changed) }
        } else if #available(iOS 27, macOS 15, *) {
            editor.dismissalConfirmationDialog("Discard unsaved bookmark changes?", shouldPresent: hasChanges) {
                discardActions
            }
        } else {
            editor.interactiveDismissDisabled(hasChanges)
        }
    }

    @ViewBuilder private var discardActions: some View {
        Button("Discard", role: .destructive) { finish() }
        Button("Keep Editing", role: .cancel) {}
    }

    private var editor: some View {
        Form {
            TextField("Bookmark name", text: $draft.name)
            ConnectionAddressField(address: $draft.address, nickname: $draft.nickname, login: $login,
                                   usesPrivilegeKey: false)
            TextField("Your nickname", text: $draft.nickname)
            ConnectionLoginFields(login: $login)
            LabeledContent("Connection identity") {
                Button { managingIdentities = true } label: { ConnectionIdentityName(uid: draft.identity?.uid) }
            }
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
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    if hasChanges { confirmingDiscard = true } else { finish() }
                }
                .keyboardShortcut(.cancelAction)
                .confirmationDialog("Discard unsaved bookmark changes?", isPresented: $confirmingDiscard,
                                    titleVisibility: .visible) { discardActions }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    #if os(macOS)
                    .keyboardShortcut(.defaultAction)
                    #endif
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
            finish()
        } catch {
            failure = error.localizedDescription
        }
    }
}
