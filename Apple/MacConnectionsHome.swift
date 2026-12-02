#if os(macOS)
import SwiftUI

struct MacConnectionsHome: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var tabs: ServerTabs
    let tabSelected: Bool
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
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
    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                detail
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                Divider()
                Button("Microphone test", systemImage: "mic") { utility = .microphone }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
            }
            .toolbar {
                if tabSelected {
                    ToolbarItemGroup(placement: .primaryAction) {
                        NewConnectionToolbarButton(tabs: tabs)
                        more
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear { selectedID = bookmarks.first?.id }
        .sheet(item: $utility, content: utilitySheet)
    }

    private var sidebar: some View {
        List {
            if bookmarks.isEmpty {
                Text("No Bookmarks").foregroundStyle(.secondary).selectionDisabled()
            } else {
                bookmarkSection
            }
        }
        .listStyle(.sidebar)
        .environment(\.sidebarRowSize, density == .compact ? .small : .medium)
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: 170, ideal: 220, max: 380)
    }

    @ViewBuilder private var detail: some View {
        if let bookmark = selectedBookmark {
            let summary = MacBookmarkSummary(bookmark)
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    if let name = summary.name { Text(verbatim: name) } else { Text("Bookmark") }
                } icon: {
                    Image(systemName: "server.rack").foregroundStyle(.tint)
                }
                .font(.title2.weight(.semibold))
                if summary.address != nil || !summary.nickname.isEmpty {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                        if let address = summary.address {
                            GridRow {
                                Text("Server address").foregroundStyle(.secondary)
                                Text(verbatim: address).textSelection(.enabled)
                            }
                        }
                        if !summary.nickname.isEmpty {
                            GridRow {
                                Text("Nickname").foregroundStyle(.secondary)
                                Text(verbatim: summary.nickname).textSelection(.enabled)
                            }
                        }
                    }
                }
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
                        inSidebar: true, selectedBookmarkID: selectedID, activate: tabs.connect(to:))
    }

    private var more: some View {
        Menu {
            SettingsLink { Label("Settings", systemImage: "gearshape") }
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

struct MacBookmarkSummary {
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
#endif
