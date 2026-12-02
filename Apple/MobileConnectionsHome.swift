#if os(iOS)
import SwiftUI

struct MobileConnectionsHome: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var tabs: ServerTabs
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(BookmarkFolders.storageKey) private var bookmarkFolderData = Data()
    @State private var utility: Utility?
    @State private var bookmarkEdit: BookmarkEdit?
    @State private var expandedFolders: Set<BookmarkFolder.ID> = []

    private enum Utility: String, Identifiable {
        case microphone, identities, contacts, diagnostics, bookmarks
        #if DEBUG
        case offlineFiles, offlineLog
        #endif

        var id: Self { self }
    }

    private var hasBookmarks: Bool {
        !ServerBookmark.saved(from: bookmarkData).isEmpty || !BookmarkFolders.saved(from: bookmarkFolderData).entries.isEmpty
    }

    private var pending: Bool { tabs.isPendingConnection(model) }

    var body: some View {
        GeometryReader { geometry in
            let layout = MobileConnectionLayout(width: geometry.size.width, horizontal: widthClass, vertical: heightClass)
            if layout.isTiled {
                MobileConnectionSplit(layout: layout) {
                    List {
                        if pending {
                            MobileServerConnectionsSection(tabs: tabs)
                        } else if hasBookmarks {
                            bookmarks(inSidebar: true)
                        } else {
                            Text("No Bookmarks").font(.subheadline).foregroundStyle(.secondary)
                                .listRowSeparator(.hidden)
                        }
                    }
                } detail: {
                    if pending {
                        ConnectionAttemptView(model: model, tabs: tabs)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    NewConnectionToolbarButton(tabs: tabs)
                                }
                            }
                    } else {
                        homeList(showsBookmarks: false)
                    }
                }
            } else {
                NavigationStack {
                    if pending {
                        VStack(spacing: 0) {
                            if tabs.showsConnectionSwitcher {
                                MobileServerConnectionMenu(tabs: tabs)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                            }
                            ConnectionAttemptView(model: model, tabs: tabs)
                        }
                    } else {
                        homeList(showsBookmarks: true)
                    }
                }
            }
        }
        .sheet(item: $utility, content: utilitySheet)
        .sheet(item: $bookmarkEdit) { edit in
            NavigationStack { BookmarkEditor(draft: edit.bookmark, login: edit.login) }
        }
    }

    private func bookmarks(inSidebar: Bool = false) -> some View {
        BookmarkSection(address: $model.address, nickname: $model.nickname,
                        identityUID: $model.selectedIdentityUID, login: $model.login,
                        connect: tabs.connect(to:), showsManagementActions: false, inSidebar: inSidebar,
                        openEditor: { bookmarkEdit = $0 },
                        folderExpansion: $expandedFolders)
    }

    private func homeList(showsBookmarks: Bool) -> some View {
        List {
            if let error = model.error {
                Section {
                    let summary = ConnectionFailureSummary(error, nickname: model.submittedNickname)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(summary.title).font(.headline)
                        if let message = summary.message { Text(message).foregroundStyle(.secondary) }
                    }
                    ConnectionFailureDetails(failure: error)
                }
            }
            if showsBookmarks && hasBookmarks {
                bookmarks()
            } else {
                VStack(spacing: 12) {
                    ContentUnavailableView {
                        Label("No connections yet", systemImage: "server.rack")
                    } description: {
                        Text("Enter a server address or paste an invite link to connect.")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    if showsBookmarks {
                        Button("New Connection", action: tabs.requestConnection)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .fixedSize()
                            .accessibilityIdentifier("mobile-home-new-connection")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            Section {
                Button("Microphone test", systemImage: "mic") { utility = .microphone }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(showsBookmarks ? .large : .inline)
        .mobileAxisToolbar { vertical in
            if showsBookmarks {
                homeActions(vertical: vertical, showsNewConnection: hasBookmarks)
            } else {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    NewConnectionToolbarButton(tabs: tabs)
                    more
                }
            }
        }
    }

    @ToolbarContentBuilder private func homeActions(vertical: Bool, showsNewConnection: Bool) -> some ToolbarContent {
        if #available(iOS 27.1, *), vertical {
            if showsNewConnection {
                ToolbarItem(placement: .primaryAction) { newConnectionButton }
                    .visibilityPriority(.high)
            }
            ToolbarItem(placement: .primaryAction) { bookmarksButton.labelStyle(.iconOnly) }
            ToolbarItem(placement: .primaryAction) { identitiesButton.labelStyle(.iconOnly) }
                .visibilityPriority(.low)
            ToolbarItem(placement: .primaryAction) { contactsButton.labelStyle(.iconOnly) }
                .visibilityPriority(.init(lowerThan: .low))
            ToolbarOverflowMenu { diagnosticsActions }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if showsNewConnection { newConnectionButton }
                more
            }
        }
    }

    private var more: some View {
        Menu {
            bookmarksButton
            identitiesButton
            contactsButton
            diagnosticsActions
        } label: {
            Label("More", systemImage: "ellipsis")
        }
    }

    private var newConnectionButton: some View {
        Button("New Connection", systemImage: "plus") { tabs.requestConnection() }
    }

    private var bookmarksButton: some View {
        Button("Manage bookmarks", systemImage: "bookmark") { utility = .bookmarks }
    }

    private var identitiesButton: some View {
        Button("Identities", systemImage: "person.text.rectangle") { utility = .identities }
    }

    private var contactsButton: some View {
        Button("Local contacts", systemImage: "person.2") { utility = .contacts }
    }

    @ViewBuilder private var diagnosticsActions: some View {
        Button("Client diagnostics", systemImage: "list.bullet.rectangle") { utility = .diagnostics }
        #if DEBUG
        Divider()
        Button("Offline files") { utility = .offlineFiles }
        Button("Offline server log") { utility = .offlineLog }
        #endif
    }

    @ViewBuilder
    private func utilitySheet(_ utility: Utility) -> some View {
        switch utility {
        case .microphone: MicrophoneTestView()
        case .identities: IdentityImportView(selectedUID: $model.selectedIdentityUID)
        case .contacts: LocalContactsView()
        case .diagnostics: ClientDiagnosticsView()
        case .bookmarks: BookmarkManager(model: model)
        #if DEBUG
        case .offlineFiles: OfflineFilesView()
        case .offlineLog: OfflineServerLogView()
        #endif
        }
    }
}
#endif
