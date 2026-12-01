#if os(iOS)
import SwiftUI

struct MobileConnectionsHome: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var tabs: ServerTabs
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(BookmarkFolders.storageKey) private var bookmarkFolderData = Data()
    @State private var utility: Utility?
    @State private var bookmarkEdit: BookmarkEdit?
    @State private var bookmarkOrderMode: EditMode = .inactive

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

    var body: some View {
        List {
            if let error = model.error {
                Section {
                    let summary = ConnectionFailureSummary(error)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(summary.title).font(.headline)
                        if let message = summary.message { Text(message).foregroundStyle(.secondary) }
                    }
                    ConnectionFailureDetails(failure: error)
                }
            }
            if hasBookmarks {
                BookmarkSection(address: $model.address, nickname: $model.nickname,
                                identityUID: $model.selectedIdentityUID, login: $model.login,
                                connect: tabs.connect(to:), showsManagementActions: false)
            } else {
                ContentUnavailableView {
                    Label("No connections yet", systemImage: "server.rack")
                } description: {
                    Text("Enter a server address or paste an invite link to connect.")
                } actions: {
                    newConnectionButton.buttonStyle(.borderedProminent).controlSize(.large)
                }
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
        .navigationBarTitleDisplayMode(.large)
        .mobileAxisToolbar { vertical in homeActions(vertical: vertical) }
        .sheet(item: $utility, onDismiss: {
            bookmarkEdit = nil
            bookmarkOrderMode = .inactive
        }, content: utilitySheet)
    }

    @ToolbarContentBuilder private func homeActions(vertical: Bool) -> some ToolbarContent {
        if #available(iOS 27.1, *), vertical {
            if hasBookmarks {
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
                if hasBookmarks { newConnectionButton }
                Menu {
                    bookmarksButton
                    identitiesButton
                    contactsButton
                    diagnosticsActions
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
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
        case .bookmarks:
            NavigationStack {
                List {
                    BookmarkSection(address: $model.address, nickname: $model.nickname,
                                    identityUID: $model.selectedIdentityUID, login: $model.login,
                                    openEditor: { bookmarkEdit = $0 })
                }
                .listStyle(.insetGrouped)
                .navigationTitle("Manage bookmarks")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if !bookmarkOrderMode.isEditing { Button("Done") { self.utility = nil } }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        let title: LocalizedStringKey = bookmarkOrderMode.isEditing ? "Done" : "Reorder"
                        Button(title) {
                            withAnimation { bookmarkOrderMode = bookmarkOrderMode.isEditing ? .inactive : .active }
                        }
                    }
                }
                .environment(\.editMode, $bookmarkOrderMode)
                .navigationDestination(isPresented: Binding(
                    get: { bookmarkEdit != nil }, set: { if !$0 { bookmarkEdit = nil } }
                )) {
                    if let edit = bookmarkEdit {
                        BookmarkEditor(draft: edit.bookmark, login: edit.login)
                            .navigationBarBackButtonHidden()
                    }
                }
            }
        #if DEBUG
        case .offlineFiles: OfflineFilesView()
        case .offlineLog: OfflineServerLogView()
        #endif
        }
    }
}
#endif
