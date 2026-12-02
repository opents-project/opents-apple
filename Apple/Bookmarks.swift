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

struct BookmarkManager: View {
    @ObservedObject var model: ServerModel
    @Environment(\.dismiss) private var dismiss
    @State private var edit: BookmarkEdit?

    var body: some View {
        NavigationStack {
            List {
                BookmarkSection(address: $model.address, nickname: $model.nickname,
                                identityUID: $model.selectedIdentityUID, login: $model.login,
                                openEditor: { edit = $0 })
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("Manage bookmarks")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                #else
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                #endif
            }
            .navigationDestination(isPresented: Binding(
                get: { edit != nil }, set: { if !$0 { edit = nil } }
            )) {
                if let edit {
                    BookmarkEditor(draft: edit.bookmark, login: edit.login)
                        #if os(iOS)
                        .navigationBarBackButtonHidden()
                        #endif
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 350)
        #endif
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
    var selectedBookmarkID: ServerBookmark.ID? = nil
    var activate: ((ServerBookmark) -> Void)? = nil
    var openEditor: ((BookmarkEdit) -> Void)? = nil
    var folderExpansion: Binding<Set<BookmarkFolder.ID>>? = nil
    @AppStorage(ServerBookmark.storageKey) private var data = Data()
    @AppStorage(BookmarkFolders.storageKey) private var folderData = Data()
    @State private var editing: BookmarkEdit?
    @State private var localExpandedFolders: Set<BookmarkFolder.ID> = []
    @State private var editingFolderName = false
    @State private var folderToRename: BookmarkFolder?
    @State private var folderName = ""
    @State private var folderToDelete: BookmarkFolder?
    @State private var failure: String?
    private var managesOrder: Bool { connect == nil && openEditor != nil }
    #if os(iOS)
    @State private var dragRows: [BookmarkRootEntry.ID: BookmarkDragRow] = [:]
    @State private var dragPreview: BookmarkDragPreview?
    private static let managementInsets = EdgeInsets(top: 15, leading: 20, bottom: 15, trailing: 20)
    #elseif os(macOS)
    @State private var orderFrames: [BookmarkRootEntry.ID: CGRect] = [:]
    @State private var dropPosition: BookmarkDropPosition?
    #endif

    private var expandedFolders: Set<BookmarkFolder.ID> {
        get { (folderExpansion ?? $localExpandedFolders).wrappedValue }
        nonmutating set { (folderExpansion ?? $localExpandedFolders).wrappedValue = newValue }
    }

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
        let root = folders.rootEntries(ungrouped: grouped[nil, default: []])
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
        let order = BookmarkOrder(ids: root.map(\.id)) { source, destination in
            reorderRoot(root, from: source, to: destination)
        }
        return Section {
            ForEach(displayedOrder(root, order: order)) { entry in
                switch entry {
                case .bookmark(let bookmark):
                    bookmarkRow(bookmark, in: nil, folders: folders, order: order)
                case .folder(let folder):
                    folderRow(folder, bookmarks: grouped[folder.id, default: []], folders: folders, order: order)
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
            if !managesOrder { Text("Bookmarks") }
        }
    }

    @ViewBuilder private func folderRow(_ folder: BookmarkFolder, bookmarks: [ServerBookmark], folders: [BookmarkFolder],
                           order: BookmarkOrder) -> some View {
        let expanded = Binding(
            get: { expandedFolders.contains(folder.id) },
            set: { if $0 { expandedFolders.insert(folder.id) } else { expandedFolders.remove(folder.id) } }
        )
        #if os(iOS)
        if managesOrder {
            orderableRow(.folder(folder.id), order: order, expanded: expanded) {
                HStack(spacing: 8) {
                    Button { expanded.wrappedValue.toggle() } label: {
                        folderLabel(folder)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    folderOptions(folder)
                }
            }
            if expanded.wrappedValue {
                if bookmarks.isEmpty {
                    Text("Empty folder").foregroundStyle(.secondary).padding(.leading, 16)
                }
                bookmarkRows(bookmarks, in: folder.id, folders: folders)
            }
        } else {
            disclosureFolderRow(folder, bookmarks: bookmarks, folders: folders, order: order, expanded: expanded)
        }
        #else
        disclosureFolderRow(folder, bookmarks: bookmarks, folders: folders, order: order, expanded: expanded)
        #endif
    }

    private func disclosureFolderRow(_ folder: BookmarkFolder, bookmarks: [ServerBookmark], folders: [BookmarkFolder],
                                     order: BookmarkOrder, expanded: Binding<Bool>) -> some View {
        DisclosureGroup(isExpanded: expanded) {
            if bookmarks.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
            bookmarkRows(bookmarks, in: folder.id, folders: folders)
        } label: {
            orderableRow(.folder(folder.id), order: order) {
                HStack {
                    folderLabel(folder)
                    Spacer()
                    if showsRowOptions { folderOptions(folder) }
                }
            }
        }
        #if os(iOS)
        .listRowSeparator(inSidebar ? .hidden : .automatic)
        #endif
    }

    @ViewBuilder private func folderLabel(_ folder: BookmarkFolder) -> some View {
        #if os(iOS)
        let title = dragPreview?.target == .folder(folder.id)
            ? Text("Move into \(folder.name)") : Text(verbatim: folder.name)
        mobileRowLabel(title, symbol: "folder").lineLimit(1)
        #else
        Label { Text(verbatim: folder.name) } icon: { Image(systemName: "folder") }
        #endif
    }

    private func folderOptions(_ folder: BookmarkFolder) -> some View {
        rowOptions("Folder options") {
            Button("Rename Folder", systemImage: "pencil") { editFolderName(folder) }
            Button("Copy Folder", systemImage: "plus.square.on.square") { copyFolder(folder) }
            Button("Delete Folder", systemImage: "trash", role: .destructive) { folderToDelete = folder }
        }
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
            let label = mobileRowLabel(Text(verbatim: bookmark.name), symbol: "server.rack")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            orderableRow(.bookmark(bookmark.id), order: order, folderID: folderID, showsDisclosureSlot: !folders.isEmpty) {
                HStack(spacing: 8) {
                    if let connect {
                        Button { connect(bookmark) } label: { label.contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                    } else {
                        label
                    }
                    if showsRowOptions {
                        rowOptions("Bookmark options") { bookmarkActions(bookmark, in: folderID, folders: folders) }
                    }
                }
            }
            .listRowSeparator(inSidebar ? .hidden : .automatic)
            .contextMenu {
                if connect != nil && !showsManagementActions {
                    bookmarkActions(bookmark, in: folderID, folders: [])
                }
            }
            #else
            orderableRow(.bookmark(bookmark.id), order: order) {
                Button { (connect ?? editBookmark)(bookmark) } label: {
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
            }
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
    private func orderableRow<Content: View>(_ id: BookmarkRootEntry.ID, order: BookmarkOrder,
                                             folderID: BookmarkFolder.ID? = nil,
                                             expanded: Binding<Bool>? = nil,
                                             showsDisclosureSlot: Bool = false,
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
                if let expanded {
                    Button { expanded.wrappedValue.toggle() } label: {
                        Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.forward")
                            .font(.footnote.weight(.semibold)).foregroundStyle(.primary)
                            .frame(width: 26, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)
                } else if showsDisclosureSlot {
                    Color.clear.frame(width: 26, height: 1).accessibilityHidden(true)
                }
            }
            .padding(.leading, folderID == nil ? 0 : 16)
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
        var preview = dragPreview ?? BookmarkDragPreview(source: id, rows: dragRows)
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

        guard folderID != nil else { return nil }
        let adjacent = rootRows.filter { $0.value.frame.minY - 16 <= point.y && point.y <= $0.value.frame.maxY + 16 }
            .min { abs($0.value.frame.midY - point.y) < abs($1.value.frame.midY - point.y) }
        return adjacent.map { .root($0.key, after: point.y >= $0.value.frame.midY) }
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
        _ bookmark: ServerBookmark, in folderID: BookmarkFolder.ID?, folders: [BookmarkFolder]
    ) -> some View {
        Button("Edit Bookmark", systemImage: "pencil") { editBookmark(bookmark) }
        if !folders.isEmpty {
            Menu("Move to Folder", systemImage: "folder") {
                if folderID != nil {
                    Button("Ungrouped") { updateFolders { $0.move(bookmark.id, to: nil) } }
                }
                ForEach(folders.filter { $0.id != folderID }) { folder in
                    Button { moveBookmark(bookmark.id, to: folder.id) } label: { Text(verbatim: folder.name) }
                }
            }
        }
        Button("Delete Bookmark", role: .destructive) { deleteBookmark(bookmark) }
    }

    private func moveBookmark(_ bookmark: ServerBookmark.ID, to folder: BookmarkFolder.ID) {
        updateFolders { $0.move(bookmark, to: folder) }
        expandedFolders.insert(folder)
    }

    private func copyFolder(_ folder: BookmarkFolder) {
        perform {
            var folders = BookmarkFolders.saved(from: folderData)
            guard folders.entries.contains(where: { $0.id == folder.id }) else { return }
            let originals = bookmarks
            let grouped = folders.groupedBookmarks(originals)
            let copy = BookmarkFolder(name: String(localized: "\(folder.name) Copy"))
            folders.add(copy)
            let store = BookmarkPasswordStore()
            var passwords: [(ServerBookmark.ID, BookmarkPasswords)] = []
            let copies = try grouped[folder.id, default: []].map { bookmark in
                var duplicate = bookmark
                duplicate.id = UUID()
                if bookmark.hasPasswords == true {
                    guard let saved = try store.load(bookmark.id) else { throw store.failure(errSecItemNotFound) }
                    passwords.append((duplicate.id, saved))
                }
                folders.move(duplicate.id, to: copy.id)
                return duplicate
            }
            folders.placeInRoot(.folder(copy.id), nextTo: .folder(folder.id), after: true,
                                ungrouped: grouped[nil, default: []])
            let copiedBookmarks = try JSONEncoder().encode(originals + copies)
            let copiedFolders = try JSONEncoder().encode(folders)
            var savedIDs: [ServerBookmark.ID] = []
            do {
                for (id, passwords) in passwords {
                    try store.save(passwords, for: id)
                    savedIDs.append(id)
                }
            } catch {
                for id in savedIDs { try? store.remove(id) }
                throw error
            }
            data = copiedBookmarks
            folderData = copiedFolders
            expandedFolders.insert(copy.id)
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
