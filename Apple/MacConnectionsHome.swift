#if os(macOS)
import SwiftUI

struct MacConnectionsHome: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var tabs: ServerTabs
    let tabSelected: Bool
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(RoomTreeDensity.storageKey) private var density = RoomTreeDensity.standard
    @State private var selectedID: ServerBookmark.ID?
    @State private var utility: Utility?
    @State private var showsToolbarTitle = false

    private enum Utility: String, Identifiable {
        case microphone, diagnostics
        #if DEBUG
        case offlinePermissions
        #endif

        var id: Self { self }
    }

    private var bookmarks: [ServerBookmark] { ServerBookmark.saved(from: bookmarkData) }
    private var selectedBookmark: ServerBookmark? { bookmarks.first { $0.id == selectedID } }
    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            GeometryReader { geometry in
                ScrollView {
                    detail
                        .frame(maxWidth: 416)
                        .padding(.horizontal, 26)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        // Center at 41% of the viewport, allowing tall content to scroll.
                        .frame(minHeight: geometry.size.height * 0.82)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .onGeometryChange(for: Bool.self) { $0.size.width >= 490 } action: { showsToolbarTitle = $0 }
            .toolbar {
                if tabSelected {
                    ToolbarItemGroup(placement: .primaryAction) {
                        NewConnectionToolbarButton(tabs: tabs, showsTitle: showsToolbarTitle)
                        more
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: bookmarkData, initial: true) {
            if selectedBookmark == nil { selectedID = bookmarks.first?.id }
        }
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

    private var detail: some View {
        VStack(spacing: 24) {
            if let bookmark = selectedBookmark {
                let summary = MacBookmarkSummary(bookmark)
                connectionHeading(summary.name.map { Text(verbatim: $0) } ?? Text("Bookmark"))
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    if let address = summary.address {
                        GridRow {
                            Text("Server address").foregroundStyle(.secondary)
                            Text(verbatim: address)
                        }
                    }
                    if !summary.nickname.isEmpty {
                        GridRow {
                            Text("Nickname").foregroundStyle(.secondary)
                            Text(verbatim: summary.nickname)
                        }
                    }
                    GridRow {
                        Text("Default room")
                            .foregroundStyle(.secondary)
                            .gridColumnAlignment(.trailing)
                        if let room = bookmark.defaultRoom, !room.isEmpty {
                            Text(verbatim: room)
                        } else {
                            Text("Server default")
                        }
                    }
                    GridRow {
                        Text("Identity").foregroundStyle(.secondary)
                        ConnectionIdentityName(uid: bookmark.connectionIdentity(fallingBackTo: model.selectedIdentityUID))
                    }
                }
                .textSelection(.enabled)
            } else {
                connectionHeading(Text("No connections yet"))
                Text("Enter a server address or paste an invite link to connect.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { connectionActions }
                VStack(spacing: 12) { connectionActions }
            }
            if let error = model.error {
                let summary = ConnectionFailureSummary(error, nickname: model.submittedNickname)
                VStack(alignment: .leading, spacing: 6) {
                    Text(summary.title).font(.headline)
                    if let message = summary.message { Text(message).foregroundStyle(.secondary) }
                    ConnectionFailureDetails(failure: error)
                }
            }
        }
    }

    private func connectionHeading(_ title: Text) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 48))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            title
                .font(.system(size: 25, weight: .semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
        }
    }

    @ViewBuilder private var connectionActions: some View {
        Button {
            if let bookmark = selectedBookmark { tabs.connect(to: bookmark) }
            else { tabs.requestConnection() }
        } label: {
            Text(selectedBookmark == nil ? LocalizedStringKey("New Connection") : "Connect")
                .frame(minWidth: 78)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        Button("Audio Settings", systemImage: "slider.horizontal.3") { utility = .microphone }
            .buttonStyle(.borderless)
    }

    private var bookmarkSection: some View {
        BookmarkSection(address: $model.address, nickname: $model.nickname, identityUID: $model.selectedIdentityUID,
                        login: $model.login, connect: { selectedID = $0.id }, showsManagementActions: false,
                        inSidebar: true, selectedBookmarkID: selectedID, activate: tabs.connect(to:))
    }

    private var more: some View {
        Menu {
            SettingsLink { Label("Settings", systemImage: "gearshape") }
            Button("Manage bookmarks", systemImage: "bookmark") { tabs.macUtility = .bookmarks }
            Button("Identities", systemImage: "person.text.rectangle") { tabs.macUtility = .identities }
            Button("Local contacts", systemImage: "person.2") { tabs.macUtility = .contacts }
            Button("Client diagnostics", systemImage: "list.bullet.rectangle") { utility = .diagnostics }
            #if DEBUG
            Divider()
            Button("Offline permission preview") { utility = .offlinePermissions }
            #endif
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
    }

    @ViewBuilder
    private func utilitySheet(_ utility: Utility) -> some View {
        switch utility {
        case .microphone: MicrophoneTestView(showsAudioSettings: true)
        case .diagnostics: ClientDiagnosticsView()
        #if DEBUG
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
