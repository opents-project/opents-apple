import Combine
import SwiftUI

@MainActor
final class ServerTabs: ObservableObject {
    struct Tab: Identifiable {
        let id = UUID()
        let model: ServerModel
    }

    struct Connection: Identifiable {
        let id = UUID()
        let sourceID: Tab.ID
        var canReplace: Bool
        var address: String
        var nickname: String
        var identityUID: String?
        var login: ConnectionLogin
        var choosesSource = false
        var replacesSource = false
        var savesBookmark = false
        var bookmarkName = ""
    }

    @Published private(set) var entries: [Tab]
    @Published private(set) var selected: Tab
    @Published var connection: Connection?
    @Published private(set) var connectionAttempt: ServerModel?
    struct ConnectionAlert {
        let title: LocalizedStringKey
        let details: String
    }
    @Published var connectionError: ConnectionAlert?
    @Published var invalidInvite = false
    @Published private(set) var manualAwayReason: String?
    let pokeInbox = PokeInbox()
    private var pendingInvite: ServerInvite?
    private var attemptObserver: AnyCancellable?
    private var observers: [Tab.ID: Set<AnyCancellable>] = [:]
    private let startConnection: @MainActor (ServerModel) -> Void
    #if os(macOS)
    @Published var showsServerLog = false
    let playbackMix = MacPlaybackMix()

    // A reconnecting selection can have no Voice. Keep another tab running
    // output-only until the selected session is ready to own the input again.
    func refreshPlayback() {
        let audio = entries.map { $0.model.audio }
        let host = selected.model.audio.voice != nil ? selected.model.audio : audio.first { $0.voice != nil }
        playbackMix.replace(audio.compactMap { $0.playbackSource })
        for connection in audio where connection !== host { connection.releasePlaybackHost() }
        host?.ensurePlaybackHost()
        updatePlaybackAvailability(host?.hasPlayer == true)
    }

    func updatePlaybackAvailability(_ available: Bool) {
        for tab in entries { tab.model.audio.setSharedPlaybackAvailable(available) }
    }

    struct PermissionDirectory: Identifiable {
        let id = UUID()
        let session: Session
        let generation: UInt64
        let server: String
    }

    enum MacUtility: Identifiable {
        case bookmarks, contacts, identities
        var id: Self { self }
    }

    @Published var permissionDirectory: PermissionDirectory?
    @Published var macUtility: MacUtility?
    #endif

    var hasActiveConnection: Bool { entries.contains { $0.model.active } }
    var showsConnectionSwitcher: Bool { entries.count > 1 }

    init(startConnection: @escaping @MainActor (ServerModel) -> Void = { $0.connect() }) {
        self.startConnection = startConnection
        let tab = Tab(model: ServerModel())
        entries = [tab]
        selected = tab
        pokeInbox.tabs = self
        observe(tab)
    }

    func setManualAwayReason(_ reason: String?, skipsPrompt: Bool = false) {
        guard manualAwayReason != reason else { return }
        manualAwayReason = reason
        if let reason {
            UserDefaults.standard.set(reason, forKey: AwayPreferences.reasonKey)
            if skipsPrompt { UserDefaults.standard.set(false, forKey: AwayPreferences.asksForReasonKey) }
        }
        for tab in entries { tab.model.setManualAwayReason(reason) }
        connectionAttempt?.setManualAwayReason(reason)
    }

    func select(_ tab: Tab) {
        guard selected.id != tab.id, entries.contains(where: { $0.id == tab.id }) else { return }
        selected.model.audio.endTalkGroup(resume: false)
        #if os(macOS)
        selected.model.audio.handoffAudio(to: tab.model.audio)
        #endif
        selected.model.setTabSelected(false)
        tab.model.setTabSelected(true)
        selected = tab
        #if os(macOS)
        refreshPlayback()
        #endif
        // Cancel old press leases before a late confirmation can open another route.
        for connection in entries { connection.model.cancelIntercomReturn() }
    }

    @discardableResult
    func openNotifiedIntercom(_ id: UUID) -> Bool {
        guard let tab = entries.first(where: { $0.model.intercomNotificationID == id }),
              tab.model.connectedSession != nil else { return false }
        select(tab)
        tab.model.pendingChatNavigation = nil
        tab.model.pendingIntercomNavigation = UUID()
        return true
    }

    #if os(iOS)
    func openNotifiedChat(_ target: MobileChatNotification) {
        guard let tab = entries.first(where: { $0.model.notificationConnectionID == target.connectionID }),
              tab.model.chatAccount != nil else { return }
        select(tab)
        tab.model.pendingIntercomNavigation = nil
        tab.model.pendingChatNavigation = target.chat
    }
    #endif

    private func close(_ tab: Tab) {
        guard entries.count > 1, let index = entries.firstIndex(where: { $0.id == tab.id }) else { return }
        if selected.id == tab.id {
            let next = index + 1 < entries.count ? index + 1 : index - 1
            let fallback = entries.first { $0.id != tab.id && $0.model.active } ?? entries[next]
            select(fallback)
        }
        tab.model.disconnect()
        observers[tab.id] = nil
        entries.remove(at: index)
        pokeInbox.refresh()
    }

    func requestConnection() {
        guard connection == nil else { return }
        var draft = newConnection()
        let data = UserDefaults.standard.data(forKey: ServerBookmark.storageKey) ?? Data()
        draft.choosesSource = !ServerBookmark.saved(from: data).isEmpty
        connection = draft
    }

    func newConnection() -> Connection {
        // Reuse the chosen identity and nickname, never another server’s credentials.
        let model = selected.model
        return Connection(sourceID: selected.id, canReplace: model.active,
                          address: "", nickname: model.nickname,
                          identityUID: model.selectedIdentityUID, login: ConnectionLogin())
    }

    #if os(iOS)
    func connectFromHome(_ draft: Connection) {
        guard connection == nil, selected.id == draft.sourceID, !selected.model.active else { return }
        connection = draft
        connect(draft)
    }
    #endif

    func openInvite(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ServerInvite.schemes.contains(scheme) else { return }
        guard let invite = ServerInvite(url.absoluteString) else {
            invalidInvite = true
            return
        }
        pendingInvite = invite
        presentPendingInvite()
    }

    func presentPendingInvite() {
        guard connection == nil, let invite = pendingInvite else { return }
        pendingInvite = nil
        let model = selected.model
        connection = Connection(sourceID: selected.id, canReplace: false,
                                address: invite.address, nickname: invite.nickname ?? model.nickname,
                                identityUID: model.selectedIdentityUID, login: ConnectionLogin(invite: invite))
    }

    func connect(to bookmark: ServerBookmark) {
        guard connection == nil else { return }
        var draft = newConnection()
        do { try draft.load(bookmark) }
        catch {
            connectionError = ConnectionAlert(title: "Connection failed", details: error.localizedDescription)
            return
        }
        connection = draft
        connect(draft)
    }

    func connect(_ draft: Connection, replacingCurrent: Bool = false) {
        var draft = draft
        draft.replacesSource = replacingCurrent && draft.canReplace
        startAttempt(draft)
    }

    func retryConnection() {
        guard let draft = connection else { return }
        startAttempt(draft)
    }

    private func startAttempt(_ draft: Connection) {
        guard connection?.id == draft.id, connectionAttempt?.active != true else { return }
        connection = draft
        stopConnectionAttempt()
        let model = ServerModel()
        model.pokeInbox = pokeInbox
        model.setTabSelected(false)
        model.setManualAwayReason(manualAwayReason)
        model.address = draft.address
        model.nickname = draft.nickname
        model.login = draft.login
        model.selectedIdentityUID = draft.identityUID
        connectionAttempt = model
        let draftID = draft.id
        attemptObserver = model.$server.filter { !$0.isEmpty }.first().sink { [weak self, weak model] _ in
            Task { @MainActor in
                guard let self, let model, self.connectionAttempt === model,
                      self.connection?.id == draftID, model.active, !model.server.isEmpty else { return }
                self.finishConnection(model, replacing: draft.replacesSource ? draft.sourceID : nil)
            }
        }
        startConnection(model)
    }

    private func finishConnection(_ model: ServerModel, replacing sourceID: Tab.ID?) {
        let tab = Tab(model: model)
        let inactiveTabs = entries.filter { !$0.model.active }
        entries.append(tab)
        observe(tab)
        select(tab)
        if let sourceID, let source = entries.first(where: { $0.id == sourceID }) { close(source) }
        inactiveTabs.forEach { observers[$0.id] = nil }
        entries.removeAll { !$0.model.active }
        pokeInbox.refresh()
        connectionAttempt = nil
        attemptObserver = nil
        connection = nil
    }

    private func stopConnectionAttempt() {
        attemptObserver = nil
        let attempt = connectionAttempt
        connectionAttempt = nil
        attempt?.disconnect()
    }

    func editConnectionAttempt() {
        stopConnectionAttempt()
    }

    func cancelConnection() {
        stopConnectionAttempt()
        connection = nil
    }

    func connectionSheetDismissed() {
        guard connection == nil else { return }
        cancelConnection()
        presentPendingInvite()
    }

    func disconnectAll() {
        if connection != nil || connectionAttempt != nil { cancelConnection() }
        for tab in entries { tab.model.disconnect() }
        observers = observers.filter { $0.key == selected.id }
        entries = [selected]
        #if os(macOS)
        selected.model.audio.setTabSelected(true)
        #endif
    }

    func requestTerminationDisconnects() -> [Session] {
        var sessions = entries.compactMap { $0.model.terminationSession }
        if let pending = connectionAttempt?.terminationSession,
           !sessions.contains(where: { $0 === pending }) {
            sessions.append(pending)
        }
        for session in sessions { session.disconnect() }
        return sessions
    }

    func disconnect(_ model: ServerModel) {
        if entries.count > 1, let tab = entries.first(where: { $0.model === model }) {
            close(tab)
            return
        }
        model.disconnect()
    }

    #if os(macOS)
    func requestPermissionDirectory() -> Bool {
        let model = selected.model
        guard let session = model.groupPermissionSession else { return false }
        if let permissionDirectory, permissionDirectory.session === session,
           permissionDirectory.generation == model.groupPermissionGeneration { return true }
        permissionDirectory = PermissionDirectory(session: session, generation: model.groupPermissionGeneration,
                                                   server: model.server)
        return true
    }

    #endif

    func label(for tab: Tab) -> (title: String, subtitle: String?) {
        let title = baseTitle(for: tab)
        let matching = entries.filter { baseTitle(for: $0) == title }
        guard matching.count > 1 else { return (title, nil) }

        let place = tab.model.currentRoom?.name ?? tab.model.nickname
        let samePlace = matching.filter { ($0.model.currentRoom?.name ?? $0.model.nickname) == place }
        guard samePlace.count > 1 else { return (title, place) }

        let nickname = tab.model.nickname
        let sameNickname = samePlace.filter { $0.model.nickname == nickname }
        if sameNickname.count > 1, let index = sameNickname.firstIndex(where: { $0.id == tab.id }) {
            let nicknameOrPlace = place == nickname ? place : "\(place) · \(nickname)"
            return (title, "\(nicknameOrPlace) · \(index + 1)")
        }
        return (title, place == nickname ? place : "\(place) · \(nickname)")
    }

    private func baseTitle(for tab: Tab) -> String {
        let model = tab.model
        if !model.server.isEmpty { return model.server }
        let address = model.address.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty ? String(localized: "Connect…") : address
    }

    private func observe(_ tab: Tab) {
        #if os(macOS)
        tab.model.audio.playbackTabs = self
        #endif
        tab.model.pokeInbox = pokeInbox
        let updates = tab.model.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        let id = tab.id
        let failures = tab.model.$error.compactMap { $0 }.sink { [weak self] error in
            Task { @MainActor in
                guard let self, let failed = self.entries.first(where: { $0.id == id }),
                      failed.model.error == error, !failed.model.active else { return }
                // The last failed selection shows its details inline on the home screen.
                // A background failure must never take focus from another server or draft.
                let selected = self.selected.id == id
                guard !selected || self.hasActiveConnection else { return }
                self.close(failed)
                if selected, self.connection == nil, self.connectionError == nil {
                    let summary = ConnectionFailureSummary(error, nickname: failed.model.submittedNickname)
                    self.connectionError = ConnectionAlert(title: summary.title,
                                                           details: failed.model.address + "\n" + error)
                }
            }
        }
        observers[id] = [updates, failures]
    }
}

extension ServerTabs.Connection {
    mutating func load(_ bookmark: ServerBookmark) throws {
        let options = try bookmark.login()
        address = bookmark.address
        nickname = bookmark.nickname
        identityUID = bookmark.connectionIdentity(fallingBackTo: identityUID)
        login = options
    }
}

private struct ServerConnectionPresentation: ViewModifier {
    @ObservedObject var tabs: ServerTabs

    #if os(iOS)
    private var showsAttempt: Bool { tabs.connectionAttempt != nil }

    private var sheetDraft: Binding<ServerTabs.Connection?> {
        Binding {
            showsAttempt ? nil : tabs.connection
        } set: { draft in
            if !showsAttempt { tabs.connection = draft }
        }
    }
    #else
    private var sheetDraft: Binding<ServerTabs.Connection?> { $tabs.connection }
    #endif

    private var retryTab: ServerTabs.Tab? {
        let model = tabs.selected.model
        guard model.reconnecting, !model.retryInBackground,
              tabs.connection == nil, tabs.connectionError == nil else { return nil }
        return tabs.selected
    }

    #if os(iOS)
    private var showsPanel: Bool { showsAttempt || retryTab != nil }

    @ViewBuilder private var mobilePanel: some View {
        if let attempt = tabs.connectionAttempt {
            ConnectionAttemptView(model: attempt, tabs: tabs)
        } else if let tab = retryTab {
            retryPanel(tab)
        }
    }
    #endif

    private func retryPanel(_ tab: ServerTabs.Tab) -> some View {
        ConnectionAttemptView(model: tab.model, tabs: tabs, continueInBackground: {
            tab.model.continueRetryInBackground()
        })
    }

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .allowsHitTesting(!showsPanel)
            .accessibilityHidden(showsPanel)
            .overlay {
                if showsPanel {
                    ZStack {
                        Color.black.opacity(0.24)
                            .ignoresSafeArea()
                            .accessibilityHidden(true)
                        mobilePanel
                            .background(.background, in: RoundedRectangle(cornerRadius: 24))
                            .clipShape(RoundedRectangle(cornerRadius: 24))
                            .shadow(color: .black.opacity(0.20), radius: 18, y: 6)
                            .accessibilityElement(children: .contain)
                            .accessibilityAddTraits(.isModal)
                            .accessibilityIdentifier("connection-attempt-panel")
                            .padding(16)
                    }
                }
            }
            .onChange(of: showsAttempt) { wasVisible, isVisible in
                if wasVisible && !isVisible { tabs.connectionSheetDismissed() }
            }
            #endif
            .sheet(item: sheetDraft, onDismiss: tabs.connectionSheetDismissed) { draft in
                ServerConnectionSheet(draft: draft, tabs: tabs)
            }
            #if os(macOS)
            .sheet(item: .constant(retryTab)) { tab in
                retryPanel(tab).interactiveDismissDisabled()
            }
            #endif
            .alert(tabs.connectionError?.title ?? "Connection failed", isPresented: Binding(
                get: { tabs.connectionError != nil }, set: { if !$0 { tabs.connectionError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: tabs.connectionError?.details ?? "")
            }
    }
}

extension View {
    func serverConnectionPresentation(_ tabs: ServerTabs) -> some View {
        modifier(ServerConnectionPresentation(tabs: tabs))
    }
}

struct NewConnectionToolbarButton: View {
    @ObservedObject var tabs: ServerTabs
    var showsTitle = false

    var body: some View {
        Button(action: tabs.requestConnection) {
            let label = Label("New Connection", systemImage: "plus")
            if showsTitle { label.labelStyle(.titleAndIcon) }
            else { label.labelStyle(.iconOnly) }
        }
        .help("New Connection")
        .disabled(tabs.connection != nil)
        .accessibilityIdentifier("connected-toolbar-new-connection")
    }
}

#if os(macOS)
struct ServerLogToolbarButton: View {
    @ObservedObject var tabs: ServerTabs

    var body: some View {
        Toggle(isOn: $tabs.showsServerLog) {
            Label("Server log", systemImage: "list.bullet.rectangle")
        }
        .toggleStyle(.button)
        .disabled(tabs.selected.model.connectedSession == nil)
        .help("Server log")
        .accessibilityIdentifier("server-log-toggle")
    }
}

struct ServerTabsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var tabs: ServerTabs

    var body: some View {
        ZStack {
            ForEach(tabs.entries) { tab in
                let selected = tab.id == tabs.selected.id
                ServerView(model: tab.model, tabSelected: selected, tabs: tabs,
                           connections: tabs.showsConnectionSwitcher
                               ? ServerConnectionsSection(tabs: tabs, showsRoomTree: !tab.model.server.isEmpty)
                               : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(selected ? 1 : 0)
                    .allowsHitTesting(selected)
                    .disabled(!selected)
                    .accessibilityHidden(!selected)
                    .zIndex(selected ? 1 : 0)
            }
        }
        .navigationTitle(tabs.selected.model.server.isEmpty
                         ? String(localized: "Connections") : tabs.selected.model.windowTitle)
        .inspector(isPresented: $tabs.showsServerLog) {
            ServerLogWindow(tabs: tabs, inInspector: true)
                .inspectorColumnWidth(min: 288, ideal: 358, max: 560)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: tabs.showsServerLog)
        .onChange(of: tabs.selected.model.server.isEmpty) { _, disconnected in
            if disconnected { tabs.showsServerLog = false }
        }
        .serverConnectionPresentation(tabs)
    }
}

struct ServerConnectionsSection: View {
    @ObservedObject var tabs: ServerTabs
    let showsRoomTree: Bool

    var body: some View {
        Section {
            ForEach(tabs.entries) { tab in
                let label = tabs.label(for: tab)
                let selected = tab.id == tabs.selected.id
                ServerConnectionRow(title: label.title, subtitle: label.subtitle ?? tab.model.currentRoom?.name,
                                    model: tab.model, selected: selected,
                                    showsRoomTree: showsRoomTree) {
                    tabs.select(tab)
                }
                .selectionDisabled()
                .contextMenu {
                    Button("Disconnect", systemImage: "bolt.horizontal.circle") { tabs.disconnect(tab.model) }
                        .disabled(!tab.model.active)
                }
            }
        } header: {
            Text("Connections")
        }
    }
}

private struct ServerConnectionRow: View {
    let title: String
    let subtitle: String?
    @ObservedObject var model: ServerModel
    let selected: Bool
    let showsRoomTree: Bool
    let open: () -> Void
    private var leadingExpansion: CGFloat { showsRoomTree ? 16 : 6 }

    var body: some View {
        HStack(spacing: 5) {
            Button(action: open) {
                HStack(spacing: 8) {
                    connectionIcon.frame(width: 16)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: title)
                            .font(.body)
                            .fontWeight(selected ? .semibold : .regular)
                        if let subtitle {
                            Text(verbatim: subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if model.unreadChat {
                        Text(model.unreadChatCount.formatted()).font(.caption.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(subtitle.map { "\(title) · \($0)" } ?? title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(status)
        }
        .frame(height: 36)
        // Match the room highlight across the disclosure inset and trailing spacing.
        .padding(.leading, leadingExpansion)
        .padding(.trailing, 6)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
                .padding(.vertical, 2)
        }
        .padding(.leading, -leadingExpansion)
        .padding(.trailing, -6)
    }

    @ViewBuilder
    private var connectionIcon: some View {
        if model.reconnecting || (model.active && model.server.isEmpty) {
            ProgressView().controlSize(.small).scaleEffect(0.7)
                .frame(height: 14)
        } else {
            Image(systemName: model.error == nil ? "server.rack" : "exclamationmark.circle")
                // Connection rows keep standard sizing even when the room list is compact.
                .font(.system(size: 13))
                .imageScale(.medium)
                .foregroundStyle(model.active ? Color.accentColor : Color.secondary)
        }
    }

    private var status: Text {
        if model.reconnecting { return Text("Reconnecting…") }
        if model.active && model.server.isEmpty { return Text("Connecting…") }
        if let error = model.error { return Text(verbatim: error) }
        if !model.active { return Text("Disconnected") }
        if model.unreadChat { return Text("\(model.unreadChatCount) unread messages") }
        return Text(verbatim: "")
    }
}
#endif

private struct ServerConnectionSheet: View {
    @State var draft: ServerTabs.Connection
    @ObservedObject var tabs: ServerTabs

    var body: some View {
        ServerConnectionForm(draft: $draft, tabs: tabs)
    }
}

struct ServerConnectionForm: View {
    @Binding var draft: ServerTabs.Connection
    @ObservedObject var tabs: ServerTabs
    #if os(iOS)
    var homeAudioSettings: (() -> Void)?
    #endif
    @State private var managingIdentities = false
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(BookmarkFolders.storageKey) private var folderData = Data()
    @State private var manualAddress = ""
    @State private var formError: String?

    private var focusesEmptyAddress: Bool {
        #if os(iOS)
        // The iPad home form is always present, even when browsing bookmarks.
        return UIDevice.current.userInterfaceIdiom != .pad || homeAudioSettings == nil
        #else
        return true
        #endif
    }

    private var canConnect: Bool {
        !ServerInvite.matches(draft.address) && !ConnectionNickname.isTooShort(draft.nickname) &&
        ![draft.address, draft.nickname].contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        Group {
            #if os(macOS)
            if let attempt = tabs.connectionAttempt {
                ConnectionAttemptView(model: attempt, tabs: tabs)
                    .interactiveDismissDisabled()
            } else {
                draftForm
            }
            #else
            if let homeAudioSettings {
                mobileForm(homeAudioSettings: homeAudioSettings)
            } else {
                draftForm
            }
            #endif
        }
        .sheet(isPresented: $managingIdentities) { IdentityImportView(selectedUID: $draft.identityUID) }
    }

    @ViewBuilder private var draftForm: some View {
        if draft.choosesSource {
            sourceChooser
        } else {
            form
        }
    }

    @ViewBuilder private var sourceChooser: some View {
        #if os(iOS)
        NavigationStack {
            sourceContent
                .navigationTitle("New Connection")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { cancelButton } }
        }
        #else
        sourceContent.frame(width: 480, height: 450)
        #endif
    }

    private var sourceContent: some View {
        VStack(spacing: 0) {
            bookmarkList
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let formError { Text(verbatim: formError).foregroundStyle(.red) }
                HStack {
                    #if os(macOS)
                    cancelButton
                    #endif
                    TextField("Address or invite link", text: $manualAddress)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .accessibilityIdentifier("connection-source-address")
                        .onSubmit(continueManually)
                    Button("Continue", action: continueManually)
                        .buttonStyle(.borderedProminent)
                        .disabled(manualAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("connection-source-continue")
                }
            }
            .padding(14)
        }
    }

    private var bookmarkList: some View {
        let bookmarks = ServerBookmark.saved(from: bookmarkData)
        let folders = BookmarkFolders.saved(from: folderData)
        let grouped = folders.groupedBookmarks(bookmarks)
        return List {
            if bookmarks.isEmpty {
                ContentUnavailableView("No Bookmarks", systemImage: "bookmark")
            } else {
                ForEach(folders.rootEntries(grouped: grouped)) { entry in
                    switch entry {
                    case .bookmark(let bookmark):
                        bookmarkRow(bookmark)
                    case .folder(let folder):
                        Section {
                            ForEach(grouped[folder.id, default: []]) { bookmarkRow($0) }
                        } header: {
                            Label(folder.name, systemImage: "folder")
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("connection-source-bookmarks")
    }

    private func bookmarkRow(_ bookmark: ServerBookmark) -> some View {
        Button {
            var selection = draft
            do {
                try selection.load(bookmark)
                selection.choosesSource = false
                draft = selection
                formError = nil
                tabs.connect(selection)
            } catch {
                formError = error.localizedDescription
            }
        } label: {
            BookmarkRowLabel(bookmark: bookmark)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connection-source-bookmark-\(bookmark.id.uuidString)")
    }

    private func continueManually() {
        let address = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        if let invite = ServerInvite(address) {
            draft.address = invite.address
            if let nickname = invite.nickname { draft.nickname = nickname }
            draft.login = ConnectionLogin(invite: invite)
        } else {
            draft.address = address
            draft.login = ConnectionLogin()
        }
        formError = nil
        draft.choosesSource = false
    }

    @ViewBuilder private var form: some View {
        #if os(iOS)
        NavigationStack {
            mobileForm()
                .navigationTitle("New Connection")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { cancelButton } }
        }
        #else
        VStack(spacing: 0) {
            Form { connectionFields }.formStyle(.grouped)
            Divider()
            HStack {
                cancelButton
                Spacer()
                if draft.canReplace {
                    Button("Replace Current Connection") { submit(replacingCurrent: true) }.disabled(!canConnect)
                }
                Button("Connect") { submit() }
                    .disabled(!canConnect)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 480, height: 450)
        #endif
    }

    #if os(iOS)
    private func mobileForm(homeAudioSettings: (() -> Void)? = nil) -> some View {
        Form {
            if homeAudioSettings != nil { MobileConnectionFailureSection(model: tabs.selected.model) }
            connectionFields
            Section {
                Button { submit() } label: {
                    Text("Connect").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canConnect || tabs.connectionAttempt != nil)
                .keyboardShortcut(.defaultAction)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                if draft.canReplace {
                    Button("Replace Current Connection") { submit(replacingCurrent: true) }
                        .disabled(!canConnect)
                }
            }
            if let homeAudioSettings {
                Section {
                    Button("Audio Settings", systemImage: "slider.horizontal.3", action: homeAudioSettings)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
    #endif

    @ViewBuilder private var connectionFields: some View {
        Section {
            ConnectionAddressField(address: $draft.address, nickname: $draft.nickname, login: $draft.login,
                                   title: "Address or invite link", label: "Server address",
                                   focusesEmptyAddress: focusesEmptyAddress)
                .accessibilityIdentifier("phone-connection-address")
            LabeledContent {
                TextField("Nickname", text: $draft.nickname, prompt: Text("Your nickname"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Nickname")
                    if ConnectionNickname.isTooShort(draft.nickname) {
                        Text("Nickname too short").font(.caption).foregroundStyle(.red)
                    }
                }
            }
        }
        Section {
            DisclosureGroup("Connection options") {
                ConnectionLoginFields(login: $draft.login)
                LabeledContent("Connection identity") {
                    Button { managingIdentities = true } label: { ConnectionIdentityName(uid: draft.identityUID) }
                }
            }
        }
        Section {
            Toggle("Save as bookmark", isOn: $draft.savesBookmark)
            if draft.savesBookmark {
                LabeledContent("Bookmark name") {
                    TextField("Bookmark name", text: $draft.bookmarkName, prompt: Text(verbatim: draft.address))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                }
            }
            if let formError { Text(verbatim: formError).foregroundStyle(.red) }
        }
    }

    private func submit(replacingCurrent: Bool = false) {
        guard canConnect else { return }
        formError = nil
        if draft.savesBookmark {
            do {
                bookmarkData = try ServerBookmark.addingConnection(name: draft.bookmarkName, address: draft.address,
                                                                   nickname: draft.nickname, identityUID: draft.identityUID,
                                                                   login: draft.login,
                                                                   to: bookmarkData)
                draft.savesBookmark = false
                draft.bookmarkName = ""
            } catch {
                formError = error.localizedDescription
                return
            }
        }
        #if os(iOS)
        if homeAudioSettings != nil {
            tabs.connectFromHome(draft)
            return
        }
        #endif
        tabs.connect(draft, replacingCurrent: replacingCurrent)
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel, action: tabs.cancelConnection)
            .keyboardShortcut(.cancelAction)
    }
}

struct ConnectionAttemptView: View {
    @ObservedObject var model: ServerModel
    let tabs: ServerTabs
    var continueInBackground: (() -> Void)? = nil

    private var failure: String? { continueInBackground == nil ? model.error : nil }

    var body: some View {
        #if os(macOS)
        panel.frame(width: 428).accessibilityIdentifier("connection-attempt-panel")
        #else
        ViewThatFits(in: .vertical) {
            panel.fixedSize(horizontal: false, vertical: true)
            ScrollView { panel }
        }
        .frame(maxWidth: 428)
        #endif
    }

    private var panel: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                summary
                if let failure { ConnectionFailureDetails(failure: failure) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    cancelButton
                    Spacer(minLength: 12)
                    recoveryActions
                }
                VStack(alignment: .trailing) {
                    cancelButton
                    recoveryActions
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(14)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure {
                let summary = ConnectionFailureSummary(failure, nickname: model.submittedNickname)
                Text(summary.title).font(.headline).accessibilityAddTraits(.isHeader)
                if let message = summary.message {
                    Text(message).foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(continueInBackground == nil ? "Connecting…" : "Reconnecting…" as LocalizedStringKey).font(.headline)
                }
            }
            Text(verbatim: model.address).foregroundStyle(.secondary).textSelection(.enabled)
            if continueInBackground != nil {
                // Read only while visible. Updating ServerModel every second would
                // invalidate all server tabs, including background room trees.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let status = model.reconnectStatus {
                        VStack(alignment: .leading, spacing: 4) {
                            if status.offline {
                                Label("Waiting for network", systemImage: "wifi.slash")
                            } else if status.retryInSeconds > 0 {
                                Text("Next attempt in \(Int(status.retryInSeconds)) s")
                            } else {
                                Text("Trying to connect…")
                            }
                            Text("Time disconnected: \(Int(clamping: status.elapsedSeconds)) s")
                                .foregroundStyle(.secondary)
                        }
                        .monospacedDigit()
                    }
                }
            }
        }
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) {
            if continueInBackground == nil {
                tabs.cancelConnection()
            } else if model.reconnecting && tabs.selected.model === model {
                tabs.disconnect(model)
            }
        }
        .keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private var recoveryActions: some View {
        if let continueInBackground {
            Button("Continue in Background", action: continueInBackground)
        } else if failure != nil {
            Button("Edit connection", action: tabs.editConnectionAttempt)
            Button("Retry", action: tabs.retryConnection).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}

struct ConnectionFailureDetails: View {
    let failure: String

    var body: some View {
        DisclosureGroup("Error details") {
            ScrollView {
                Text(verbatim: failure)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            }
            .frame(maxHeight: 124)
        }
    }
}

enum ConnectionNickname {
    static func isTooShort(_ nickname: String) -> Bool {
        (1...2).contains(nickname.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count)
    }
}

struct ConnectionFailureSummary {
    let title: LocalizedStringKey
    let message: LocalizedStringKey?

    init(_ failure: String, nickname: String) {
        let code = failure.lowercased().filter(\.isLetter)
        let hostDisconnect = String(localized: "The server ended the connection with a host message.")
        if failure.hasPrefix(String(localized: "Kicked from server") + "\n") {
            title = "Kicked from server"
            message = nil
        } else if failure == hostDisconnect || failure.hasPrefix(hostDisconnect + "\n") {
            title = "Connection closed"
            message = "The server ended the connection with a host message."
        } else if failure == String(localized: "Connection closed") {
            title = "Connection closed"
            message = nil
        } else if failure.hasPrefix("Failed to resolve address: Invalid IP") ||
            failure.hasPrefix("Failed to resolve address: Failed to parse port:") {
            title = "Invalid server address"
            message = "Check the server address and port, then try again."
        } else if failure.hasPrefix("Failed to resolve address:") {
            title = "Couldn’t resolve server address"
            message = "Check the server name and your network connection."
        } else if failure.hasPrefix("Failed to connect to server at "),
                  failure.contains("kind: NetworkUnreachable") || failure.contains("kind: NetworkDown") {
            title = "Network unavailable"
            message = "Check your network connection and try again."
        } else if failure.hasPrefix("Failed to connect to server at "),
                  failure.contains("Io(Os { code: 1, kind: PermissionDenied,") ||
                  failure.contains("Io(Os { code: 13, kind: PermissionDenied,") {
            title = "Network access blocked on this device"
            message = "Check your firewall and VPN settings. For a local server, also check OpenTS’s Local Network permission."
        } else if failure == String(localized: "Server connection timed out") || failure.contains("Connect(TsProto(Timeout(") {
            title = "Connection timed out"
            message = "The server didn’t respond. Check the server address, port, and network, then try again."
        } else if failure == "Server refused connection: ConnectFailedBanned" {
            title = "Banned from server"
            message = "Contact the server administrator for access."
        } else if code.contains("serverinvalidpassword") || code.contains("clientinvalidpassword") {
            title = "Incorrect server password"
            message = "Edit the connection and check the password under Connection options."
        } else if code.contains("channelinvalidpassword") {
            title = "Incorrect room password"
            message = "Edit the connection and check the default room password."
        } else if code.contains("clientnicknameinuse") {
            title = "Nickname already in use"
            message = "Edit the connection and choose a different nickname."
        } else if failure == "Server refused connection: ParameterInvalidSize", ConnectionNickname.isTooShort(nickname) {
            title = "Nickname too short"
            message = "Edit the connection and enter a longer nickname."
        } else if code.contains("servermaxclientsreached") {
            title = "Server is full"
            message = "Try again when a slot becomes available."
        } else if code.contains("clienttoomanyclonesconnected") {
            title = "This identity is already connected"
            message = "Use a different identity or disconnect an existing session with this identity before retrying."
        } else if code.contains("clientcouldnotvalidateidentity") || code.contains("identitylevelcorrupted") ||
                    failure.hasPrefix("The server needs an identity of level ") ||
                    failure.hasPrefix("The server requested an identity of level ") {
            title = "Server rejected this identity"
            message = "Check the server’s identity requirements or try a different identity."
        } else {
            title = "Connection failed"
            message = nil
        }
    }
}
