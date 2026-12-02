#if os(macOS)
import SwiftUI

struct MacConnectionsHome: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var tabs: ServerTabs
    let tabSelected: Bool
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(BookmarkFolders.storageKey) private var bookmarkFolderData = Data()
    @AppStorage(ChannelTreeDensity.storageKey) private var density = ChannelTreeDensity.standard
    @State private var selectedID: ServerBookmark.ID?
    @State private var utility: Utility?

    private enum Utility: String, Identifiable {
        case microphone, identities, contacts, bookmarks, diagnostics
        #if DEBUG
        case offlineFiles, offlineLog, offlinePermissions
        #endif

        var id: Self { self }
    }

    private var bookmarks: [ServerBookmark] { ServerBookmark.saved(from: bookmarkData) }
    private var selectedBookmark: ServerBookmark? { bookmarks.first { $0.id == selectedID } }
    private var pending: Bool { tabs.isPendingConnection(model) }
    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                detail
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                if !pending {
                    Divider()
                    Button("Microphone test", systemImage: "mic") { utility = .microphone }
                        .buttonStyle(.borderless)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                }
            }
            .toolbar {
                if tabSelected {
                    ToolbarItem(placement: .primaryAction) { more }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear { selectedID = bookmarks.first?.id }
        .sheet(item: $utility, content: utilitySheet)
    }

    private var sidebar: some View {
        List {
            if pending {
                ServerConnectionsSection(tabs: tabs, showsChannelTree: false)
            } else {
                HStack {
                    Text("Connections").font(.headline)
                    Spacer()
                    Button {
                        tabs.requestConnection()
                    } label: {
                        Label("New Connection", systemImage: "plus").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("New Connection")
                }
                .selectionDisabled()
                if bookmarks.isEmpty && BookmarkFolders.saved(from: bookmarkFolderData).entries.isEmpty {
                    Text("No Bookmarks").foregroundStyle(.secondary).selectionDisabled()
                } else {
                    bookmarkSection
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.sidebarRowSize, density == .compact ? .small : .medium)
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: 170, ideal: 220, max: 380)
    }

    @ViewBuilder private var detail: some View {
        if pending {
            ConnectionAttemptView(model: model, tabs: tabs)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let bookmark = selectedBookmark {
            VStack(alignment: .leading, spacing: 12) {
                Label { Text(verbatim: bookmark.name) } icon: { Image(systemName: "server.rack").foregroundStyle(.tint) }
                    .font(.title2.weight(.semibold))
                Text(verbatim: bookmark.address).foregroundStyle(.secondary).textSelection(.enabled)
                Button("Connect") { tabs.connect(to: bookmark) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                if let error = model.error { Text(verbatim: error).foregroundStyle(.red) }
            }
            .padding(22)
        } else {
            VStack(spacing: 12) {
                Text("No connections yet").font(.title2.weight(.semibold))
                Button("New Connection") { tabs.requestConnection() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                if let error = model.error { Text(verbatim: error).foregroundStyle(.red) }
            }
            .multilineTextAlignment(.center)
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var bookmarkSection: some View {
        BookmarkSection(address: $model.address, nickname: $model.nickname, identityUID: $model.selectedIdentityUID,
                        login: $model.login, connect: { selectedID = $0.id }, showsManagementActions: false,
                        selectedBookmarkID: selectedID, activate: tabs.connect(to:))
    }

    private var more: some View {
        Menu {
            Button("Manage bookmarks", systemImage: "bookmark") { utility = .bookmarks }
            Button("Identities", systemImage: "person.text.rectangle") { utility = .identities }
            Button("Local contacts", systemImage: "person.2") { utility = .contacts }
            Button("Client diagnostics", systemImage: "list.bullet.rectangle") { utility = .diagnostics }
            #if DEBUG
            Divider()
            Button("Offline files") { utility = .offlineFiles }
            Button("Offline server log") { utility = .offlineLog }
            Button("Offline permission preview") { utility = .offlinePermissions }
            #endif
        } label: {
            Label("More", systemImage: "ellipsis")
        }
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
        case .offlinePermissions: OfflinePermissionsView()
        #endif
        }
    }
}
#endif
