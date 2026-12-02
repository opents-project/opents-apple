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
        var replacesSource = false
    }

    @Published private(set) var entries: [Tab]
    @Published private(set) var selected: Tab
    @Published var connection: Connection?
    @Published private(set) var connectionAttempt: ServerModel?
    @Published private(set) var pendingConnectionTab: Tab?
    @Published var connectionError: String?
    @Published var invalidInvite = false
    private var pendingInvite: ServerInvite?
    private var attemptObserver: AnyCancellable?
    private var observers: [Tab.ID: Set<AnyCancellable>] = [:]
    private let startConnection: @MainActor (ServerModel) -> Void
    #if os(macOS)
    struct PermissionDirectory: Identifiable {
        let id = UUID()
        let session: Session
        let generation: UInt64
        let server: String
    }

    @Published var permissionDirectory: PermissionDirectory?
    private var audioLease: (token: UUID, target: Tab)?
    #endif

    var hasActiveConnection: Bool { entries.contains { $0.model.active } }
    var showsConnectionSwitcher: Bool { entries.count > 1 }

    func isPendingConnection(_ model: ServerModel) -> Bool {
        pendingConnectionTab?.model === model
    }

    init(startConnection: @escaping @MainActor (ServerModel) -> Void = { $0.connect() }) {
        self.startConnection = startConnection
        let tab = Tab(model: ServerModel())
        entries = [tab]
        selected = tab
        observe(tab)
    }

    func select(_ tab: Tab) {
        guard selected.id != tab.id, entries.contains(where: { $0.id == tab.id }) else { return }
        #if os(macOS)
        finishAudioLease(restoreSelection: false)
        selected.model.audio.handoffAudio(to: tab.model.audio)
        #endif
        selected.model.setTabSelected(false)
        tab.model.setTabSelected(true)
        selected = tab
    }

    #if os(iOS)
    func openNotifiedChat(_ target: MobileChatNotification) {
        guard let tab = entries.first(where: { $0.model.notificationConnectionID == target.connectionID }),
              tab.model.chatAccount != nil else { return }
        select(tab)
        tab.model.pendingChatNavigation = target.chat
    }
    #endif

    func close(_ tab: Tab) {
        let closesPending = tab.id == pendingConnectionTab?.id
        if closesPending {
            pendingConnectionTab = nil
            connection = nil
            stopConnectionAttempt()
        }
        guard entries.count > 1, let index = entries.firstIndex(where: { $0.id == tab.id }) else { return }
        if selected.id == tab.id {
            let next = index + 1 < entries.count ? index + 1 : index - 1
            let fallback = entries.first { $0.id != tab.id && $0.model.active } ?? entries[next]
            select(fallback)
        } else {
            #if os(macOS)
            finishAudioLease()
            #endif
        }
        if !closesPending { tab.model.disconnect() }
        observers[tab.id] = nil
        entries.remove(at: index)
    }

    func requestConnection() {
        guard connection == nil else { return }
        #if os(macOS)
        finishAudioLease()
        #endif
        connection = makeConnection()
    }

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
        var draft = makeConnection()
        do { try draft.load(bookmark) }
        catch { connectionError = error.localizedDescription; return }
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
        var draft = draft
        let opensTab = pendingConnectionTab == nil && !draft.replacesSource && hasActiveConnection
        if opensTab { draft.canReplace = false }
        connection = draft
        stopConnectionAttempt()
        let model = pendingConnectionTab?.model ?? ServerModel()
        if pendingConnectionTab == nil { model.setTabSelected(false) }
        model.address = draft.address
        model.nickname = draft.nickname
        model.login = draft.login
        model.selectedIdentityUID = draft.identityUID
        connectionAttempt = model
        if opensTab {
            let tab = Tab(model: model)
            pendingConnectionTab = tab
            entries.append(tab)
            observe(tab)
            select(tab)
        }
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
        if isPendingConnection(model) {
            pendingConnectionTab = nil
        } else {
            let tab = Tab(model: model)
            let inactiveTabs = entries.filter { !$0.model.active }
            entries.append(tab)
            observe(tab)
            select(tab)
            if let sourceID, let source = entries.first(where: { $0.id == sourceID }) { close(source) }
            inactiveTabs.forEach { observers[$0.id] = nil }
            entries.removeAll { !$0.model.active }
        }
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
        if let pendingConnectionTab {
            close(pendingConnectionTab)
        } else {
            stopConnectionAttempt()
            connection = nil
        }
    }

    func connectionSheetDismissed() {
        guard connection == nil else { return }
        cancelConnection()
        presentPendingInvite()
    }

    func disconnectAll() {
        if connection != nil || connectionAttempt != nil || pendingConnectionTab != nil { cancelConnection() }
        #if os(macOS)
        finishAudioLease(restoreSelection: false)
        #endif
        for tab in entries { tab.model.disconnect() }
        observers = observers.filter { $0.key == selected.id }
        entries = [selected]
        #if os(macOS)
        selected.model.audio.setTabSelected(true)
        #endif
    }

    func disconnect(_ model: ServerModel) {
        if let pendingConnectionTab, model === pendingConnectionTab.model {
            close(pendingConnectionTab)
            return
        }
        if entries.count > 1, let tab = entries.first(where: { $0.model === model }) {
            close(tab)
            return
        }
        #if os(macOS)
        let disconnectsSelection = model === selected.model
        finishAudioLease(restoreSelection: !disconnectsSelection)
        #endif
        model.disconnect()
        #if os(macOS)
        if disconnectsSelection { model.audio.setTabSelected(true) }
        #endif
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

    func leaseAudio(for tab: Tab) -> UUID? {
        guard audioLease == nil, entries.contains(where: { $0.id == tab.id }),
              tab.model.active, !tab.model.server.isEmpty else { return nil }
        let token = UUID()
        audioLease = (token, tab)
        if selected.id != tab.id {
            selected.model.audio.setTabSelected(false)
            tab.model.audio.setTabSelected(true)
        }
        return token
    }

    func ownsAudioLease(_ token: UUID) -> Bool { audioLease?.token == token }

    func releaseAudio(_ token: UUID) {
        guard ownsAudioLease(token) else { return }
        finishAudioLease()
    }

    private func finishAudioLease(restoreSelection: Bool = true) {
        guard let lease = audioLease else { return }
        audioLease = nil
        lease.target.model.audio.press(false)
        if selected.id != lease.target.id {
            lease.target.model.audio.setTabSelected(false)
            if restoreSelection { selected.model.audio.setTabSelected(true) }
        }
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

    private func makeConnection() -> Connection {
        let model = selected.model
        return Connection(sourceID: selected.id, canReplace: model.active,
                          address: model.address, nickname: model.nickname, identityUID: model.selectedIdentityUID,
                          login: model.login.withoutInvitePrivilegeKey)
    }

    private func observe(_ tab: Tab) {
        #if os(macOS)
        tab.model.audio.resolveWhisperShortcutTargets = { [weak self, weak model = tab.model] in
            guard let self, let model, selected.model === model, audioLease == nil,
                  model.connectedSession != nil, !model.joining, let server = model.channelTreeServerKey,
                  !model.identityUID.isEmpty else { return nil }
            let account = ChatAccount(server: server, identity: model.identityUID)
            let selection = WhisperTargetSelection.load(for: account)
            return VisibleWhisperTargets(model.channels).active(selection)
        }
        #endif
        let updates = tab.model.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        let id = tab.id
        let failures = tab.model.$error.compactMap { $0 }.sink { [weak self] error in
            Task { @MainActor in
                guard let self, let failed = self.entries.first(where: { $0.id == id }),
                      self.pendingConnectionTab?.id != id,
                      failed.model.error == error, !failed.model.active,
                      self.entries.contains(where: { $0.id != id && $0.model.active }) else { return }
                self.close(failed)
                self.connectionError = error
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
    @Environment(\.horizontalSizeClass) private var widthClass
    #endif

    private var showsStatusOverlay: Bool {
        #if os(iOS)
        widthClass == .regular && tabs.connectionAttempt != nil && tabs.pendingConnectionTab == nil
        #else
        false
        #endif
    }

    private var hidesSheet: Bool {
        showsStatusOverlay || (tabs.pendingConnectionTab != nil && tabs.connectionAttempt != nil)
    }

    private var sheetDraft: Binding<ServerTabs.Connection?> {
        Binding {
            hidesSheet ? nil : tabs.connection
        } set: { draft in
            if !hidesSheet { tabs.connection = draft }
        }
    }

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!showsStatusOverlay)
            .accessibilityHidden(showsStatusOverlay)
            .overlay {
                #if os(iOS)
                if showsStatusOverlay, let attempt = tabs.connectionAttempt {
                    ConnectionAttemptView(model: attempt, tabs: tabs, showsInlineOverlay: true)
                }
                #endif
            }
            .sheet(item: sheetDraft, onDismiss: tabs.connectionSheetDismissed) { draft in
                ServerConnectionSheet(draft: draft, tabs: tabs)
            }
            .onChange(of: showsStatusOverlay) { wasVisible, isVisible in
                if wasVisible && !isVisible { tabs.connectionSheetDismissed() }
            }
            .alert("Connection failed", isPresented: Binding(
                get: { tabs.connectionError != nil }, set: { if !$0 { tabs.connectionError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: tabs.connectionError ?? "")
            }
    }
}

extension View {
    func serverConnectionPresentation(_ tabs: ServerTabs) -> some View {
        modifier(ServerConnectionPresentation(tabs: tabs))
    }
}

#if os(macOS)
struct ServerTabsView: View {
    @ObservedObject var tabs: ServerTabs

    var body: some View {
        ZStack {
            ForEach(tabs.entries) { tab in
                let selected = tab.id == tabs.selected.id
                ServerView(model: tab.model, tabSelected: selected, tabs: tabs,
                           connections: tabs.showsConnectionSwitcher || tab.model.active
                               ? ServerConnectionsSection(tabs: tabs, showsChannelTree: !tab.model.server.isEmpty)
                               : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(selected ? 1 : 0)
                    .allowsHitTesting(selected)
                    .disabled(!selected)
                    .accessibilityHidden(!selected)
                    .zIndex(selected ? 1 : 0)
            }
        }
        .navigationTitle(tabs.selected.model.server.isEmpty && !tabs.isPendingConnection(tabs.selected.model)
                         ? String(localized: "Connections") : tabs.selected.model.windowTitle)
        .serverConnectionPresentation(tabs)
    }
}

struct ServerConnectionsSection: View {
    @ObservedObject var tabs: ServerTabs
    let showsChannelTree: Bool

    var body: some View {
        Section {
            ForEach(tabs.entries) { tab in
                let label = tabs.label(for: tab)
                let selected = tab.id == tabs.selected.id
                ServerConnectionRow(title: label.title, subtitle: label.subtitle ?? tab.model.currentRoom?.name,
                                    model: tab.model, audio: tab.model.audio, selected: selected,
                                    showsChannelTree: showsChannelTree) {
                    tabs.select(tab)
                }
                .selectionDisabled()
                .contextMenu {
                    if tab.model.audio.voice != nil && !tab.model.reconnecting {
                        ConnectionAudioActions(audio: tab.model.audio, inMenu: true)
                        Divider()
                    }
                    let pending = tabs.isPendingConnection(tab.model)
                    let disconnectTitle: LocalizedStringKey = pending || (tab.model.active && tab.model.server.isEmpty)
                        ? "Cancel Connection" : "Disconnect"
                    Button(disconnectTitle, systemImage: "bolt.horizontal.circle") { tabs.disconnect(tab.model) }
                        .disabled(!tab.model.active && !pending)
                }
            }
        } header: {
            HStack {
                Text("Connections")
                Spacer()
                Button {
                    tabs.requestConnection()
                } label: {
                    Label("New Connection", systemImage: "plus")
                        .labelStyle(.iconOnly)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("New Connection")
            }
        }
    }
}

private struct ServerConnectionRow: View {
    let title: String
    let subtitle: String?
    @ObservedObject var model: ServerModel
    @ObservedObject var audio: VoiceAudio
    let selected: Bool
    let showsChannelTree: Bool
    let open: () -> Void
    private var leadingExpansion: CGFloat { showsChannelTree ? 16 : 6 }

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
            if audio.voice != nil && !model.reconnecting {
                ConnectionAudioActions(audio: audio)
            }
        }
        .frame(height: 36)
        // Match the channel highlight across the disclosure inset and trailing spacing.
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
                // Connection rows keep standard sizing even when the channel list is compact.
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

struct ServerConnectionSheet: View {
    @State var draft: ServerTabs.Connection
    @ObservedObject var tabs: ServerTabs
    @State private var managingIdentities = false
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @State private var savesBookmark = false
    @State private var bookmarkName = ""
    @State private var formError: String?

    private var canConnect: Bool {
        !ServerInvite.matches(draft.address) && !ConnectionNickname.isTooShort(draft.nickname) &&
        ![draft.address, draft.nickname].contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        Group {
            if let attempt = tabs.connectionAttempt {
                ConnectionAttemptView(model: attempt, tabs: tabs)
                    .interactiveDismissDisabled()
            } else {
                form
            }
        }
        .sheet(isPresented: $managingIdentities) { IdentityImportView(selectedUID: $draft.identityUID) }
    }

    @ViewBuilder private var form: some View {
        #if os(iOS)
        NavigationStack { mobileForm }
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
    private var mobileForm: some View {
        Form {
            connectionFields
            Section {
                Button("Connect") { submit() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                    .disabled(!canConnect)
                    .keyboardShortcut(.defaultAction)
                    .listRowBackground(Color.clear)
                if draft.canReplace {
                    Button("Replace Current Connection") { submit(replacingCurrent: true) }
                        .disabled(!canConnect)
                }
            }
        }
        .navigationTitle("New Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { cancelButton } }
    }
    #endif

    @ViewBuilder private var connectionFields: some View {
        Section {
            ConnectionAddressField(address: $draft.address, nickname: $draft.nickname, login: $draft.login,
                                   title: "Address or invite link", label: "Server address")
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
            Toggle("Save as bookmark", isOn: $savesBookmark)
            if savesBookmark {
                LabeledContent("Bookmark name") {
                    TextField("Bookmark name", text: $bookmarkName, prompt: Text(verbatim: draft.address))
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
        if savesBookmark {
            do {
                bookmarkData = try ServerBookmark.addingConnection(name: bookmarkName, address: draft.address,
                                                                   nickname: draft.nickname, identityUID: draft.identityUID,
                                                                   login: draft.login,
                                                                   to: bookmarkData)
                savesBookmark = false
                bookmarkName = ""
            } catch {
                formError = error.localizedDescription
                return
            }
        }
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
    var showsInlineOverlay = false

    @ViewBuilder
    var body: some View {
        #if os(macOS)
        panel.frame(width: 428)
        #else
        if showsInlineOverlay { wideStatusOverlay } else { compactContent }
        #endif
    }

    private var panel: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                summary(alignment: .leading)
                if let failure = model.error { ConnectionFailureDetails(failure: failure) }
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

    #if os(iOS)
    private var wideStatusOverlay: some View {
        ZStack {
            Color.black.opacity(0.24).ignoresSafeArea().accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                widePanel.fixedSize(horizontal: false, vertical: true)
                ScrollView { widePanel }
            }
            .frame(maxWidth: 428)
            .background(.background, in: RoundedRectangle(cornerRadius: 24))
            .shadow(color: .black.opacity(0.16), radius: 20, y: 8)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityIdentifier("connection-attempt-panel")
            .padding(20)
        }
    }

    @ViewBuilder private var widePanel: some View {
        if model.error == nil {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) {
                    summary(alignment: .leading)
                    Spacer(minLength: 0)
                    cancelButton
                }
                VStack(alignment: .leading, spacing: 12) {
                    summary(alignment: .leading)
                    cancelButton
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(20)
        } else {
            panel
        }
    }

    private var compactContent: some View {
        VStack(spacing: 16) {
            summary(alignment: .center)
            ViewThatFits(in: .horizontal) {
                HStack {
                    cancelButton
                    recoveryActions
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack {
                    cancelButton
                    recoveryActions
                }
            }
            if let failure = model.error { ConnectionFailureDetails(failure: failure).frame(maxWidth: 380) }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    #endif

    private func summary(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 8) {
            if let failure = model.error {
                let summary = ConnectionFailureSummary(failure, nickname: model.submittedNickname)
                Text(summary.title).font(.headline).accessibilityAddTraits(.isHeader)
                if let message = summary.message {
                    Text(message).foregroundStyle(.secondary)
                }
            } else if alignment == .leading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting…").font(.headline)
                }
            } else {
                ProgressView("Connecting…")
            }
            Text(verbatim: model.address).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel, action: tabs.cancelConnection).keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private var recoveryActions: some View {
        if model.error != nil {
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
        if failure.hasPrefix("Failed to resolve address: Invalid IP") ||
            failure.hasPrefix("Failed to resolve address: Failed to parse port:") {
            title = "Invalid server address"
            message = "Check the server address and port, then try again."
        } else if failure == String(localized: "Server connection timed out") || failure.contains("Connect(TsProto(Timeout(") {
            title = "Connection timed out"
            message = "The server didn’t respond. Check the server address, port, and network, then try again."
        } else if code.contains("serverinvalidpassword") || code.contains("clientinvalidpassword") {
            title = "Incorrect server password"
            message = "Edit the connection and check the password under Connection options."
        } else if code.contains("channelinvalidpassword") {
            title = "Incorrect channel password"
            message = "Edit the connection and check the default channel password."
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
