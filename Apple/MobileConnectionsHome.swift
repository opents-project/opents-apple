#if os(iOS)
import SwiftUI

extension View {
    @ViewBuilder
    func mobileManagementPage() -> some View {
        if #available(iOS 18, *), UIDevice.current.userInterfaceIdiom == .pad {
            presentationSizing(.page)
        } else {
            self
        }
    }
}

struct MobileConnectionsHome: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var tabs: ServerTabs
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @State private var utility: Utility?
    @State private var bookmarkEdit: BookmarkEdit?
    // Keep the inline form alive when resizing an iPad window or folding the phone.
    @State private var inlineDraft: ServerTabs.Connection

    init(model: ServerModel, tabs: ServerTabs) {
        self.model = model
        self.tabs = tabs
        _inlineDraft = State(initialValue: tabs.newConnection())
    }

    private enum Utility: String, Identifiable {
        case audioSettings, identities, contacts, diagnostics, bookmarks, settings

        var id: Self { self }
    }

    private var hasBookmarks: Bool {
        !ServerBookmark.saved(from: bookmarkData).isEmpty
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = MobileConnectionLayout(width: geometry.size.width, horizontal: widthClass, vertical: heightClass)
            if layout.isTiled {
                MobileConnectionSplit(layout: layout, detailOnly: !hasBookmarks) {
                    List { bookmarks(inSidebar: true) }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.visible)
                        .navigationTitle("Bookmarks")
                } detail: {
                    ServerConnectionForm(draft: $inlineDraft, tabs: tabs,
                                         homeAudioSettings: { utility = .audioSettings })
                        .frame(maxWidth: 480)
                        .frame(maxWidth: .infinity)
                        .background(Color(uiColor: .systemGroupedBackground))
                        .navigationTitle("New Connection")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { more } }
                }
            } else {
                NavigationStack { homeList }
            }
        }
        .onChange(of: model.selectedIdentityUID) { _, uid in inlineDraft.identityUID = uid }
        .sheet(item: $utility, content: utilitySheet)
        .sheet(item: $bookmarkEdit) { edit in
            NavigationStack { BookmarkEditor(draft: edit.bookmark, login: edit.login) }
        }
    }

    private func bookmarks(inSidebar: Bool = false) -> some View {
        BookmarkSection(address: $model.address, nickname: $model.nickname,
                        identityUID: $model.selectedIdentityUID, login: $model.login,
                        connect: tabs.connect(to:), showsManagementActions: false, inSidebar: inSidebar,
                        openEditor: { bookmarkEdit = $0 })
    }

    private var homeList: some View {
        List {
            MobileConnectionFailureSection(model: model)
            if hasBookmarks {
                bookmarks()
            } else {
                VStack(spacing: 12) {
                    ContentUnavailableView {
                        Label("No connections yet", systemImage: "server.rack")
                    } description: {
                        Text("Enter a server address or paste an invite link to connect.")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Button("New Connection", action: tabs.requestConnection)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("mobile-home-new-connection")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            Section {
                Button {
                    utility = .audioSettings
                } label: {
                    HStack(spacing: MobileBookmarkRowLayout.iconSpacing) {
                        Image(systemName: "slider.horizontal.3")
                            .frame(width: MobileBookmarkRowLayout.iconWidth)
                            .accessibilityHidden(true)
                        Text("Audio Settings")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if hasBookmarks { NewConnectionToolbarButton(tabs: tabs) }
                more
            }
        }
    }

    private var more: some View {
        Menu {
            Button("Settings", systemImage: "gearshape") { utility = .settings }
            bookmarksButton
            identitiesButton
            contactsButton
            Button("Client diagnostics", systemImage: "list.bullet.rectangle") { utility = .diagnostics }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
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

    @ViewBuilder
    private func utilitySheet(_ utility: Utility) -> some View {
        switch utility {
        case .audioSettings: MicrophoneTestView(showsAudioSettings: true)
        case .identities: IdentityImportView(selectedUID: $model.selectedIdentityUID)
        case .contacts: LocalContactsView()
        case .diagnostics: ClientDiagnosticsView()
        case .bookmarks: BookmarkManager(model: model)
        case .settings: AppSettingsView(model: model)
        }
    }
}

struct MobileConnectionFailureSection: View {
    @ObservedObject var model: ServerModel

    var body: some View {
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
    }
}
#endif
