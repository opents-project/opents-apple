import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(macOS)
private struct DetailReveal<Detail: View>: View, Animatable {
    let width: CGFloat
    let detail: () -> Detail
    var animatableData: CGFloat

    var body: some View {
        Color.clear
            .frame(width: max(0, animatableData))
            .overlay(alignment: .leading) {
                if animatableData > 0 {
                    detail().frame(width: width).frame(maxHeight: .infinity)
                }
            }
            .clipped()
    }
}

struct MacDetailSplit<Content: View, Detail: View>: View {
    let visible: Bool
    @ViewBuilder var content: () -> Content
    @ViewBuilder var detail: () -> Detail
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @State private var width: CGFloat = 350
    @GestureState private var drag: CGFloat = 0

    private func bounded(_ value: CGFloat) -> CGFloat { min(460, max(310, value)) }

    var body: some View {
        let current = bounded(width + drag)
        HStack(spacing: 0) {
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
            // Reveal a fixed-width detail view so labels don't reflow during the slide.
            DetailReveal(width: current, detail: detail, animatableData: visible ? current : 0)
                .overlay(alignment: .leading) {
                    if visible { divider.transition(.opacity) }
                }
                .allowsHitTesting(visible)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: visible)
        }
        .clipped()
    }

    private var divider: some View {
        let sign: CGFloat = direction == .leftToRight ? -1 : 1
        return Divider()
            .frame(width: 8)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($drag) { value, delta, _ in delta = sign * value.translation.width }
                .onEnded { width = bounded(width + sign * $0.translation.width) })
            .accessibilityElement()
            .accessibilityLabel("Details width")
            .accessibilityValue(Text(Int(width).formatted()))
            .accessibilityAdjustableAction { width = bounded(width + ($0 == .increment ? 10 : -10)) }
            .offset(x: -4)
    }
}

struct MacServerWorkspace {
    enum Page { case rooms, chat, intercom }
    private(set) var page: Page = .rooms
    private(set) var returnPage: Page?
    private var expanded: Set<Page> = [.chat]

    var showsDetails: Bool {
        get { expanded.contains(page) }
        set {
            guard page != .rooms else { return }
            if newValue { expanded.insert(page) } else { expanded.remove(page) }
        }
    }

    mutating func select(_ target: Page) {
        page = target
        returnPage = nil
    }

    mutating func revealSelection(alongside: Bool) {
        guard page != .rooms else { return }
        if alongside {
            showsDetails = true
        } else {
            returnPage = page
            page = .rooms
        }
    }
}
#endif

struct ConnectedServerView: View {
    @ObservedObject var model: ServerModel
    @ObservedObject var pokeInbox: PokeInbox
    @ObservedObject private var contacts = LocalContacts.shared
    var tabSelected = true
    #if os(macOS)
    var tabs: ServerTabs? = nil
    var connections: ServerConnectionsSection? = nil
    #else
    var mobileTabs: ServerTabs? = nil
    #endif
    @State private var selection: SidebarSelection?
    @State private var copiedInvite: InviteReceipt?

    private struct InviteReceipt: Identifiable {
        let id = UUID()
        let message: String
    }
    @State private var expansionServerKey: String?
    @State private var roomQuery = ""
    @State private var findingRoom = false
    #if os(iOS)
    @FocusState private var sidebarSearchFocused: Bool
    @State private var roomSearchCollapsed = false
    @Environment(\.accessibilityReduceMotion) private var reduceRoomSearchMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var roomVoiceOver
    #endif
    @State private var savedExpansion = RoomExpansion()
    @State private var revealedRooms: Set<UInt64> = []
    @State private var confirmedRoom: UInt64?
    @State private var scrollRequest: RoomScrollRequest?
    #if os(iOS)
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var widePhoneSplit = false
    @State private var roomViewport = MobileRoomViewport()
    @State private var mobilePage = MobilePage.overview
    @State private var intercomExpanded = false

    private var fullScreenIntercom: Bool {
        intercomExpanded && mobilePage == .talk && isSelectedConnection && model.connectedSession != nil
    }
    @State private var pageOpenedFromCompactDetail = false
    @State private var returnToChat = false
    private var showsInspector: Bool { !usesCompactNavigation && detailFitsAlongside && !fullScreenIntercom }
    #else
    @State private var compactColumn = NavigationSplitViewColumn.detail
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var workspace = MacServerWorkspace()
    #endif
    @State private var detailFitsAlongside = false
    #if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reducePanelMotion
    @State private var chatScrollPositions = ChatScrollPositions()
    @State private var phoneDetailsVisible = true
    @State private var expandedPages: Set<MobilePage> = [.chat]
    @State private var logPanel: MobileManagementTarget?
    @State private var logSheet: MobileManagementTarget?
    @State private var fitsPagePicker = false
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private var detailsVisible: Bool {
        get { isPad ? expandedPages.contains(mobilePage) : phoneDetailsVisible }
        nonmutating set {
            if !isPad { phoneDetailsVisible = newValue }
            else if mobilePage != .overview {
                if newValue { expandedPages.insert(mobilePage) }
                else { expandedPages.remove(mobilePage) }
            }
        }
    }
    #endif
    @State private var chatSelection: ChatConversation?
    @State private var editorTarget: RoomEditorTarget?
    @State private var roomPlacement: RoomActionTarget?
    @State private var roomDeletion: RoomActionTarget?
    @State private var roomDeletionError: String?
    @State private var fileTarget: RoomFileTarget?
    @State private var moderationTarget: MemberModerationTarget?
    @State private var moderationError: String?
    @State private var moderatingMember = false
    @State private var moveTarget: MemberGroupAssignmentTarget?
    @State private var playbackTarget: MemberSelection?
    @State private var pokeTarget: MemberPokeTarget?
    @State private var showingIdentity = false
    #if os(iOS)
    @State private var presentedIdentityUID = ""
    @State private var showingBookmarkManager = false
    @State private var mobileManagementTarget: MobileManagementTarget?
    @State private var mobileGroupAssignment: MobileGroupAssignment?
    #endif
    @State private var savingConnectionBookmark: BookmarkEdit?
    @State private var showingContacts = false
    #if os(iOS)
    @State private var showingSettings = false
    #endif
    @State private var offlineMessagesTarget: OfflineMessagesTarget?
    @State private var privilegeKeyTarget: PrivilegeKeyTarget?
    @State private var memberComplaintTarget: MemberComplaintTarget?
    @State private var temporaryPasswordsTarget: TemporaryPasswordsTarget?
    #if os(macOS)
    @State private var serverComplaintsTarget: ServerComplaintsTarget?
    @State private var privilegeKeyManagementTarget: PrivilegeKeyTarget?
    @State private var serverPropertiesTarget: ServerPropertiesTarget?
    @State private var serverMembersTarget: ServerMembersTarget?
    #endif
    @State private var directPermissionTarget: DirectPermissionEditorTarget?
    @State private var memberPermissionTarget: MemberGroupAssignmentTarget?
    @State private var nicknameTarget: NicknameEditTarget?
    @State private var talkPowerRequestTarget: TalkPowerTarget?
    @State private var talkPowerChanging = false
    @State private var talkPowerError: TalkPowerFailure?
    @State private var prioritySpeakerError: TalkPowerFailure?
    @State private var verifiedPrioritySpeakerPermission: PrioritySpeakerPermissionKey?
    @State private var checkingPrioritySpeakerPermission = false
    @State private var verifiedGroupAssignment: GroupAssignmentAvailability?
    @State private var lockedRoom: Room?
    @State private var password = ""
    #if os(macOS)
    @State private var memberGroupAssignment: MemberGroupAssignmentTarget?
    @State private var sidebarPrioritySpeakerMember: MemberSelection?
    @State private var memberDragTargets = MemberDragTargets()
    @State private var memberMoveInProgress = false
    @State private var memberMoveError: String?
    @State private var changingRoomGroup = false
    @State private var roomGroupError: String?
    @State private var ownRoomGroupChange: RoomGroupChange?
    @State private var banListTarget: ServerBanListTarget?
    @State private var showRecovery = false
    @State private var talkPanelID = UUID()
    @AppStorage(RoomTreeDensity.storageKey) private var roomTreeDensity = RoomTreeDensity.standard
    #endif
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass

    private var usesCompactNavigation: Bool { usesPhoneColumnNavigation || widthClass == .compact }
    #endif

    private var usesPhoneColumnNavigation: Bool {
        #if os(iOS)
        Self.startsInRoomList && !widePhoneSplit
        #else
        false
        #endif
    }

    private static var startsInRoomList: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    private struct Location: Equatable {
        let serverKey: String?
        let path: [UInt64]?
        let retrying: Bool
    }

    private struct RoomScrollRequest: Equatable {
        let serverKey: String?
        let room: UInt64
        let nonce = UUID()
    }

    private struct RoomFileTarget: Identifiable {
        let room: Room
        let session: Session
        let serverKey: String?
        let id = UUID()
    }

    #if os(macOS)
    private struct RoomGroupChange {
        let target: MemberGroupAssignmentTarget
        let group: ListedGroup
    }
    #else
    private struct MobileManagementTarget: Identifiable {
        let id = UUID()
        let session: Session
        let generation: UInt64
    }

    private struct MobileGroupAssignment: Identifiable {
        let target: MemberGroupAssignmentTarget
        let kind: GroupKind
        var id: UUID { target.id }
    }
    #endif

    private var selectedDetailTitle: String {
        selectedMember?.member.name ?? selectedRoom?.name ?? model.server
    }

    #if os(iOS)
    private enum MobilePage: Hashable {
        case overview, chat, talk
    }

    private var roomSearchBar: some View {
        HStack(spacing: 6) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find rooms or members", text: $roomQuery)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($sidebarSearchFocused)
                    .submitLabel(.search)
                if !roomQuery.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { roomQuery = "" }
                        .labelStyle(.iconOnly).foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
            }
            .padding(.leading, 10)
            .frame(minHeight: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            if sidebarSearchFocused {
                Button("Cancel", action: dismissRoomSearch)
            } else {
                mobileDetailRoomActions.frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func mobileRoomList(tiled: Bool) -> some View {
        let pinned = sidebarSearchFocused || !roomQuery.isEmpty || roomVoiceOver
        let hidden = roomSearchCollapsed && !pinned
        return VStack(spacing: 0) {
            // Keep the field mounted so Command-F can focus it while collapsed.
            roomSearchBar
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: hidden ? 0 : nil, alignment: .bottom)
                .clipped()
                .allowsHitTesting(!hidden)
                .accessibilityHidden(hidden)
            sidebar(tiled: tiled)
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(DragGesture(minimumDistance: 16, coordinateSpace: .global)
                    .onChanged { value in
                        guard !pinned, abs(value.translation.height) > abs(value.translation.width) else { return }
                        let delta = value.translation.height
                        if delta >= 16 {
                            roomSearchCollapsed = false
                        } else if delta <= -16 && roomViewport.canScroll {
                            roomSearchCollapsed = true
                        }
                    })
        }
        .animation(reduceRoomSearchMotion ? nil : .easeOut(duration: 0.18), value: hidden)
        .onChange(of: pinned) { _, active in
            if active { roomSearchCollapsed = false }
        }
        .onDisappear { roomSearchCollapsed = false }
    }

    private func mobileSidebar(tiled: Bool, availableWidth: CGFloat) -> some View {
        Group {
            if tiled {
                mobileRoomList(tiled: true)
            } else {
                let auxiliaryVisible = mobilePage != .overview && compactColumn == .sidebar
                VStack(spacing: 0) {
                    if !fullScreenIntercom { mobileSections(tiled: false) }
                    Group {
                        if auxiliaryVisible {
                            mobileAuxiliaryPage
                        } else {
                            mobileRoomList(tiled: false)
                        }
                    }
                    .overlay(alignment: .top) {
                        if compactColumn == .sidebar && !fullScreenIntercom, let inbox = pendingPokes {
                            PokeOverlay(inbox: inbox, wide: false)
                        }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(mobileTabs == nil ? .automatic : .inline)
        .mobileServerConnectionToolbar(tabs: tabSelected && !tiled ? mobileTabs : nil,
                                       navigationTitle: tiled && !isPad ? String(localized: "Rooms") : model.server,
                                       titleLimit: connectionTitleLimit(availableWidth, back: false))
        .mobileAxisToolbar { vertical in
            if tabSelected && !tiled {
                mobileActions(vertical: vertical, column: .sidebar)
            } else if tabSelected && tiled && isPad {
                if let inbox = pendingPokes {
                    ToolbarItem(placement: .topBarTrailing) { PokeToolbarButton(inbox: inbox, wide: true) }
                }
            }
        }
        .toolbar(fullScreenIntercom ? .hidden : .automatic, for: .navigationBar)
    }

    private func mobileDetail(tiled: Bool, availableWidth: CGFloat) -> some View {
        let auxiliaryVisible = mobilePage != .overview && (tiled || compactColumn == .detail)
        let inlinePages = tiled && isPad && fitsPagePicker && mobileTabs != nil && tabSelected
        let title = auxiliaryVisible ? model.server : selectedDetailTitle
        return VStack(spacing: 0) {
            if !fullScreenIntercom && !inlinePages && (tiled || auxiliaryVisible) {
                mobileSections(tiled: tiled)
            }
            HStack(spacing: 0) {
                if auxiliaryVisible {
                    mobileAuxiliaryPage
                } else {
                    roomDetail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if tiled && showsInspector {
                    if let target = logPanel, isCurrentLog(target) {
                        logInspector(target)
                            .transition(.move(edge: .trailing))
                    } else if auxiliaryVisible && detailsVisible && selection != nil {
                        detailInspector
                            .transition(.move(edge: .trailing))
                    }
                }
            }
            .clipped()
            .animation(isPad && !reducePanelMotion ? .easeInOut(duration: 0.22) : nil, value: logPanel?.id)
            .animation(isPad && !reducePanelMotion ? .easeInOut(duration: 0.22) : nil, value: detailsVisible)
            .overlay(alignment: tiled ? .topTrailing : .top) {
                if (tiled || compactColumn == .detail) && !fullScreenIntercom, let inbox = pendingPokes {
                    PokeOverlay(inbox: inbox, wide: tiled)
                }
            }
        }
        // The sidebar is resizable independently of the window.
        .onGeometryChange(for: Bool.self, of: { $0.size.width >= 460 }) { fitsPagePicker = $0 }
        .onGeometryChange(for: Bool.self, of: { $0.size.width >= 720 }) { detailFitsAlongside = $0 }
        .navigationBarTitleDisplayMode(.inline)
        .mobileServerConnectionToolbar(tabs: tabSelected && !tiled ? mobileTabs : nil,
                                       navigationTitle: inlinePages ? "" : title,
                                       titleLimit: connectionTitleLimit(availableWidth, back: true))
        .mobileAxisToolbar { vertical in
            if tabSelected {
                if tiled, let mobileTabs {
                    if isPad {
                        if inlinePages {
                            let pages = ToolbarItem(placement: .topBarLeading) {
                                mobilePagePicker(tiled: true)
                                    .frame(width: showsInspector ? 300 : 232)
                            }
                            if #available(iOS 26.0, *) {
                                pages.sharedBackgroundVisibility(.hidden)
                            } else {
                                pages
                            }
                        }
                        if showsInspector {
                            ToolbarItemGroup(placement: .topBarTrailing) {
                                detailPanelToggle
                                logPanelToggle
                            }
                            if #available(iOS 26.0, *) {
                                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                            }
                        }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if !isPad, let inbox = pendingPokes { PokeToolbarButton(inbox: inbox, wide: true) }
                        GlobalAwayButton(tabs: mobileTabs)
                        NewConnectionToolbarButton(tabs: mobileTabs)
                        Menu { moreActions() } label: {
                            Label("More", systemImage: "ellipsis")
                        }
                    }
                } else {
                    mobileActions(vertical: vertical, column: .detail)
                }
            }
        }
        .toolbar(fullScreenIntercom ? .hidden : .automatic, for: .navigationBar)
    }

    private func selectPage(_ selected: MobilePage, tiled: Bool) {
        if !isPad && selected != mobilePage && selected != .overview {
            detailsVisible = selected == .chat
        }
        mobilePage = selected
        if !tiled && selected == .overview {
            pageOpenedFromCompactDetail = false
            selection = nil
            compactColumn = .sidebar
        }
    }

    private func mobilePagePicker(tiled: Bool) -> some View {
        let count = model.unreadChatCount
        let page = Binding(get: { mobilePage }, set: { selectPage($0, tiled: tiled) })
        let picker = Picker("Server page", selection: page) {
            Text(tiled ? "Details" : "Rooms").tag(MobilePage.overview)
            (count > 0 && !isPad ? Text("Chat (\(count))") : Text("Chat")).tag(MobilePage.chat)
            if mobileTabs != nil { Text("Intercom").tag(MobilePage.talk) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("server.sections")
        return picker
            .frame(maxWidth: isPad && tiled ? 440 : .infinity)
            .overlay(alignment: .top) {
                if isPad && count > 0 {
                    Text(count > 99 ? "99+" : count.formatted())
                        .font(.caption2.bold()).monospacedDigit()
                        .foregroundStyle(.white).padding(.horizontal, 5).frame(minHeight: 16)
                        .background(.red, in: Capsule()).offset(x: 26, y: -7)
                        .allowsHitTesting(false)
                        .accessibilityLabel(Text("\(count) unread messages"))
                }
            }
    }

    private func mobileSections(tiled: Bool) -> some View {
        mobilePagePicker(tiled: tiled)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
    }

    private var detailPanelToggle: some View {
        let available = mobilePage != .overview && selection != nil
        let selected = available && detailsVisible && logPanel == nil
        return Toggle(isOn: Binding(get: { selected }, set: { visible in
            logPanel = nil
            detailsVisible = visible
        })) {
            Label("Details", systemImage: "sidebar.right")
        }
        .toggleStyle(.button)
        .disabled(!available)
        .help(selected ? Text("Hide Details") : Text("Show Details"))
        .accessibilityIdentifier("ipad.details")
    }

    private var logPanelToggle: some View {
        Toggle(isOn: Binding(get: { logPanel != nil }, set: { visible in
            if visible != (logPanel != nil) { toggleLog() }
        })) {
            Label("Server log", systemImage: "list.bullet.rectangle")
        }
        .toggleStyle(.button)
        .disabled(model.connectedSession == nil)
        .help("Server log")
        .accessibilityIdentifier("ipad.server-log")
    }

    private func isCurrentLog(_ target: MobileManagementTarget) -> Bool {
        isSelectedConnection && model.connectedSession === target.session && model.generation == target.generation
    }

    private func resetManagement() {
        mobileManagementTarget = nil
        logPanel = nil
        logSheet = nil
    }

    private func toggleLog() {
        guard isSelectedConnection, let session = model.connectedSession else { return }
        if logPanel != nil { logPanel = nil; return }
        let target = MobileManagementTarget(session: session, generation: model.generation)
        if showsInspector { logPanel = target } else { logSheet = target }
    }

    private func logInspector(_ target: MobileManagementTarget) -> some View {
        HStack(spacing: 0) {
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text("Server log").font(.headline)
                    Spacer()
                    Button { logPanel = nil } label: {
                        Label("Close", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .foregroundStyle(.secondary).hoverEffect(.highlight)
                }
                .padding(.leading, 16).padding(.trailing, 6)
                Divider()
                LiveServerLogView(session: target.session, generation: target.generation,
                                  server: model.server, inInspector: true).id(target.id)
            }
            .frame(width: 328)
        }
    }

    @ViewBuilder private var mobileAuxiliaryPage: some View {
        switch mobilePage {
        case .overview:
            EmptyView()
        case .chat:
            ChatView(model: model, selection: $chatSelection, viewRoom: viewChatRoom, writeOffline: writeOffline, scrollPositions: chatScrollPositions)
                .id(model.chatAccount)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .talk:
            if isSelectedConnection, let mobileTabs {
                if model.connectedSession != nil {
                    TalkGroupPanel(tabs: mobileTabs, expanded: $intercomExpanded)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("Reconnecting…")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
    #else
    private var detailTitle: String {
        if workspace.page == .intercom { return String(localized: "Intercom") }
        return workspace.page == .chat ? String(localized: "Text chat") : selectedDetailTitle
    }

    private var splitSidebar: some View {
        sidebar()
            .searchable(text: $roomQuery, isPresented: $findingRoom,
                        placement: .sidebar, prompt: "Find rooms or members")
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 170, ideal: 245, max: 440)
    }

    private func splitDetail(alongside: Bool) -> some View {
        detailContent(chatAlongside: alongside)
            .onGeometryChange(for: Bool.self, of: { $0.size.width >= 740 }) { detailFitsAlongside = $0 }
            .toolbar {
                if tabSelected { regularActions }
            }
    }
    #endif

    @StateObject private var artwork = ServerArtwork()
    #if os(iOS)
    @State private var showingClientDiagnostics = false
    #endif

    private var artworkContext: ServerArtworkContext? {
        guard isSelectedConnection, let session = model.connectedSession else { return nil }
        return .init(store: artwork, session: session, generation: model.generation)
    }

    private var visibleHostMessage: HostMessagePrompt? {
        guard isSelectedConnection, let prompt = model.hostMessagePrompt,
              !HostMessagePreferences.contains(prompt) else { return nil }
        return prompt
    }

    var body: some View {
        connectionContent.environment(\.serverArtwork, artworkContext)
            .overlay(alignment: .top) { inviteFeedback }
            #if os(iOS)
            .allowsHitTesting(visibleHostMessage == nil)
            .accessibilityHidden(visibleHostMessage != nil)
            .overlay {
                if let prompt = visibleHostMessage {
                    HostMessageDialog(prompt: prompt) { ignore in
                        model.acknowledgeHostMessage(prompt, ignore: ignore)
                    }
                    .id(prompt.id)
                }
            }
            #else
            .sheet(item: Binding<HostMessagePrompt?>(get: { visibleHostMessage }, set: { _ in })) { prompt in
                HostMessageSheet(prompt: prompt) { ignore in
                    model.acknowledgeHostMessage(prompt, ignore: ignore)
                }
            }
            #endif
            .task(id: groupAssignmentProbe) {
                await refreshGroupAssignment(groupAssignmentProbe)
            }
            #if os(macOS)
            .focusedSceneValue(\.macConnectionMenu, isSelectedConnection ? macConnectionMenu : nil)
            #else
            .sheet(isPresented: $showingBookmarkManager) { BookmarkManager(model: model) }
            #endif
            .sheet(item: $savingConnectionBookmark) { edit in
                NavigationStack { BookmarkEditor(draft: edit.bookmark, login: edit.login) }
                    #if os(macOS)
                    .frame(minWidth: 400, minHeight: 420)
                    #endif
            }
        #if os(iOS)
            .sheet(isPresented: $showingClientDiagnostics) { ClientDiagnosticsView() }
            .sheet(item: $logSheet) { target in
                if isCurrentLog(target) {
                    NavigationStack {
                        LiveServerLogView(session: target.session, generation: target.generation, server: model.server)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { logSheet = nil }
                                }
                            }
                    }
                }
            }
            .onChange(of: showsInspector) { _, fits in
                if !fits && !fullScreenIntercom { logPanel = nil }
            }
            .sheet(item: $mobileManagementTarget) { target in
                MobileServerManagement(model: model, session: target.session, generation: target.generation) {
                    isSelectedConnection && mobileManagementTarget?.id == target.id &&
                        model.connectedSession === target.session && model.generation == target.generation
                }
            }
            .onChange(of: model.connectedSession.map(ObjectIdentifier.init)) { _, _ in resetManagement() }
            .onChange(of: model.generation) { _, _ in resetManagement() }
            .sheet(item: $mobileGroupAssignment) { assignment in
                MemberGroupAssignmentView(model: model, target: assignment.target, kind: assignment.kind)
            }
            .onChange(of: mobilePage) { _, page in
                if page != .talk { intercomExpanded = false }
                if page != .overview && usesCompactNavigation { dismissRoomSearch() }
            }
            .onChange(of: fullScreenIntercom, initial: true) { _, active in
                model.audio.setIntercomOnly(active)
            }
            .onChange(of: model.connectedSession == nil) { _, disconnected in if disconnected { intercomExpanded = false } }
            .onChange(of: isSelectedConnection) { _, selected in
                if !selected {
                    resetManagement()
                    mobileGroupAssignment = nil
                    intercomExpanded = false
                }
            }
        #endif
    }

    private var connectionContent: some View {
        #if os(macOS)
        memberMoveFeedback(roomActionDialogs(connectionDialogs(serverPermissionDialogs(memberGroupDialogs))))
        #else
        roomActionDialogs(connectionDialogs(memberActionDialogs))
        #endif
    }

    #if os(macOS)
    private func memberMoveFeedback(_ content: some View) -> some View {
        content.alert("Couldn’t Move Member", isPresented: Binding {
            tabSelected && memberMoveError != nil
        } set: { visible in
            if !visible { memberMoveError = nil }
        }) {
            Button("OK") { memberMoveError = nil }
        } message: {
            if let memberMoveError {
                Text(NSLocalizedString(memberMoveError, comment: "Member move error"))
            }
        }
    }

    private func requestMemberMove(_ member: MemberSelection, source: UInt64, destination: UInt64) {
        guard tabSelected, tabs?.selected.model === model || tabs == nil, !model.reconnecting,
              !memberMoveInProgress,
              let current = findMember(member), !current.member.isSelf, current.room.id == source,
              destination != source, model.room(destination) != nil else { return }
        memberMoveInProgress = true
        memberMoveError = nil
        Task {
            let error = await model.changeRoom(.moveMember(clientId: member.clientID, databaseId: member.databaseID,
                                                              source: source, destination: destination),
                                                  generation: member.generation)
            memberMoveInProgress = false
            guard model.generation == member.generation,
                  tabs?.selected.model === model || tabs == nil else { return }
            memberMoveError = error
        }
    }
    #endif

    private func roomActionDialogs(_ content: some View) -> some View {
        content
            .sheet(item: $roomPlacement) { target in
                RoomPlacementView(model: model, target: target)
            }
            .onChange(of: tabSelected) { _, selected in
                if !selected {
                    roomPlacement = nil
                    roomDeletion = nil
                    roomDeletionError = nil
                }
            }
            .alert("Delete room?", isPresented: Binding {
                tabSelected && roomDeletion != nil
            } set: { visible in
                if !visible { roomDeletion = nil }
            }, presenting: roomDeletion) { target in
                Button("Cancel", role: .cancel) { }
                Button("Delete room", role: .destructive) {
                    Task { await deleteRoom(target) }
                }
            } message: { target in
                Text(verbatim: target.room.name)
            }
            .alert("Couldn’t Delete Room", isPresented: Binding {
                tabSelected && roomDeletionError != nil
            } set: { visible in
                if !visible, tabSelected { roomDeletionError = nil }
            }) {
                Button("OK") { roomDeletionError = nil }
            } message: {
                if let roomDeletionError {
                    Text(NSLocalizedString(roomDeletionError, comment: "Room deletion error"))
                }
            }
    }

    private func deleteRoom(_ target: RoomActionTarget) async {
        guard tabSelected, model.room(target.room.id) != nil else { return }
        let error = await model.changeRoom(.delete(room: target.room.id), generation: target.generation)
        guard tabSelected, model.generation == target.generation else { return }
        roomDeletionError = error
    }

    private var pendingPokes: PokeInbox? {
        guard isSelectedConnection, !pokeInbox.items.isEmpty else { return nil }
        return pokeInbox
    }

    private var connectionLayout: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 600
            #if os(iOS)
            let layout = MobileConnectionLayout(width: geometry.size.width, horizontal: widthClass, vertical: heightClass)
            #endif
            VStack(spacing: 0) {
                #if os(iOS)
                serverSplit(layout: layout)
                voiceFooter(compact: narrow, shown: !fullScreenIntercom)
                #else
                serverSplit(alongside: detailFitsAlongside)
                voiceFooter(compact: narrow)
                #endif
            }
            #if os(macOS)
            .overlay(alignment: .topTrailing) {
                if let inbox = pendingPokes { PokeOverlay(inbox: inbox, wide: true) }
            }
            #endif
        }
    }

    private func voiceFooter(compact: Bool, shown: Bool = true) -> some View {
        VStack(spacing: 0) {
            Divider()
            VoiceControls(model: model, audio: model.audio, compact: compact,
                          revealRoom: revealCurrent, shown: shown,
                          requestTalkPower: canRequestSelfTalkPower ? toggleSelfTalkPowerRequest : nil,
                          requestPending: selfMember?.talkPowerRequest != nil, changingRequest: talkPowerChanging)
        }
        .frame(height: shown ? nil : 0)
        .clipped()
        .allowsHitTesting(shown)
        .accessibilityHidden(!shown)
    }

    #if os(iOS)
    private func serverSplit(layout: MobileConnectionLayout) -> some View {
        MobileConnectionSplit(layout: layout, compactColumn: $compactColumn, detailOnly: fullScreenIntercom) {
            mobileSidebar(tiled: layout.isTiled, availableWidth: layout.width)
        } detail: {
            mobileDetail(tiled: layout.isTiled, availableWidth: layout.width)
        }
        .background {
            if tabSelected && !fullScreenIntercom {
                if isPad {
                    Group {
                        Button("Rooms") { selectPage(.overview, tiled: layout.isTiled) }.keyboardShortcut("1")
                        Button("Chat") { selectPage(.chat, tiled: layout.isTiled) }.keyboardShortcut("2")
                        if mobileTabs != nil {
                            Button("Intercom") { selectPage(.talk, tiled: layout.isTiled) }.keyboardShortcut("3")
                        }
                        Button("Server log", action: toggleLog).keyboardShortcut("l", modifiers: [.option, .command])
                    }
                    .frame(width: 0, height: 0).clipped().accessibilityHidden(true)
                }
                Button("Find rooms or members") {
                    if layout.isTiled {
                        sidebarSearchFocused = true
                    } else {
                        returnToChat = false
                        pageOpenedFromCompactDetail = false
                        mobilePage = .overview
                        compactColumn = .sidebar
                        sidebarSearchFocused = true
                    }
                }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0).clipped().accessibilityHidden(true)
            }
        }
        .onChange(of: compactColumn) { _, column in
            if !layout.isTiled && column == .sidebar && returnToChat {
                returnToChat = false
                mobilePage = .chat
            } else if !layout.isTiled && column == .sidebar && pageOpenedFromCompactDetail {
                mobilePage = .overview
                pageOpenedFromCompactDetail = false
            }
        }
        .onChange(of: layout.isTiled, initial: true) { _, tiled in
            if tiled {
                returnToChat = false
                pageOpenedFromCompactDetail = false
                if mobilePage == .overview, selection == nil, let current = model.currentRoomID {
                    selection = .room(current)
                }
            } else if mobilePage != .overview && !pageOpenedFromCompactDetail {
                compactColumn = .sidebar
            }
        }
        .onChange(of: layout.isWidePhone, initial: true) { _, split in
            widePhoneSplit = split
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    #else
    private func serverSplit(alongside: Bool) -> some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            splitSidebar
        } detail: {
            splitDetail(alongside: alongside)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            if tabSelected { ToolbarItem(placement: .navigation) { sidebarVisibilityButton } }
        }
        .onChange(of: detailTitle, initial: true) { _, title in
            model.updateWindowTitle(title)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    #endif

    private var connectionLifecycle: some View {
        connectionLayout
        .onChange(of: model.chatAccount) { chatSelection = nil }
        .onChange(of: model.pendingIntercomNavigation, initial: true) { _, request in
            guard let request else { return }
            model.pendingIntercomNavigation = nil
            #if os(macOS)
            talkPanelID = request
            showWorkspace(.intercom)
            #else
            intercomExpanded = false
            pageOpenedFromCompactDetail = usesCompactNavigation && compactColumn == .detail
            if !isPad { detailsVisible = false }
            mobilePage = .talk
            #endif
        }
        .onChange(of: model.pendingChatNavigation, initial: true) { _, target in
            guard let target else { return }
            model.pendingChatNavigation = nil
            showChat(target)
        }
        .onChange(of: location, initial: true) { old, new in
            updateLocation(new, followingReconnect: old.retrying)
        }
        #if os(macOS)
        .task(id: model.reconnecting) {
            if model.reconnecting {
                showRecovery = true
            } else if showRecovery {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                showRecovery = false
            }
        }
        #endif
        .onChange(of: selection) { _, target in
            #if os(macOS)
            if case .member(let member)? = target {
                sidebarPrioritySpeakerMember = member
            } else {
                sidebarPrioritySpeakerMember = nil
            }
            #else
            verifiedPrioritySpeakerPermission = nil
            #endif
            if case .member? = target {
                presentSelection()
            }
        }
        .onChange(of: selection != nil && selectedRoom == nil && selectedMember == nil && !model.reconnecting) { _, missing in
            if missing, let current = model.currentRoomID { locate(current) }
        }
        .onChange(of: canEditSelf) { _, available in
            if !available {
                nicknameTarget = nil
                talkPowerRequestTarget = nil
            }
        }
        .onChange(of: model.generation) { _, generation in
            if let nicknameTarget, nicknameTarget.generation != generation { self.nicknameTarget = nil }
            if let talkPowerRequestTarget, talkPowerRequestTarget.generation != generation { self.talkPowerRequestTarget = nil }
            if let pokeTarget, pokeTarget.member.generation != generation { self.pokeTarget = nil }
        }
        .onChange(of: model.connectedSession.map(ObjectIdentifier.init)) { _, session in
            if let nicknameTarget, ObjectIdentifier(nicknameTarget.session) != session { self.nicknameTarget = nil }
            if let talkPowerRequestTarget, ObjectIdentifier(talkPowerRequestTarget.session) != session { self.talkPowerRequestTarget = nil }
            if let pokeTarget, ObjectIdentifier(pokeTarget.session) != session { self.pokeTarget = nil }
        }
    }

    private var connectionSelfActions: some View {
        connectionLifecycle
        .sheet(item: $nicknameTarget) { target in
            NicknameEditView(target: target) { name in
                guard nicknameTarget?.id == target.id, isSelectedConnection else { return "Connection interrupted" }
                return await model.changeNickname(name, session: target.session, generation: target.generation)
            }
        }
        .onChange(of: model.currentRoomID) { _, room in
            if let talkPowerRequestTarget, talkPowerRequestTarget.room != room {
                self.talkPowerRequestTarget = nil
            }
        }
        .sheet(item: $talkPowerRequestTarget) { target in
            TalkPowerRequestView { reason in
                guard talkPowerRequestTarget?.id == target.id else { return .interrupted }
                return await changeTalkPower(.request(reason: reason), in: target)
            }
        }
        .alert("Couldn’t Change Talk Power", isPresented: Binding(get: { isSelectedConnection && talkPowerError != nil }, set: { visible in
            if !visible { talkPowerError = nil }
        }), presenting: talkPowerError) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(verbatim: error.userMessage)
        }
        .alert("Couldn’t Change Priority Speaker", isPresented: Binding(get: { isSelectedConnection && prioritySpeakerError != nil }, set: { visible in
            if !visible { prioritySpeakerError = nil }
        }), presenting: prioritySpeakerError) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(verbatim: error.userMessage)
        }
    }

    private var observedConnection: some View {
        connectionSelfActions
        .onChange(of: model.connectedSession.map(ObjectIdentifier.init)) { _, _ in
            prioritySpeakerError = nil
        }
        .sheet(item: $editorTarget) { target in
            RoomManagementView(model: model, target: target)
        }
        .onChange(of: tabSelected) { _, selected in
            if !selected {
                fileTarget = nil
                pokeTarget = nil
                talkPowerRequestTarget = nil
                talkPowerError = nil
            }
        }
        .onChange(of: model.fileSession.map(ObjectIdentifier.init)) { _, session in
            if let target = fileTarget, ObjectIdentifier(target.session) != session { fileTarget = nil }
        }
        .onChange(of: model.roomTreeServerKey) { _, key in
            if let target = fileTarget, let key, target.serverKey != key { fileTarget = nil }
        }
        .sheet(item: $fileTarget) { target in
            RoomFilesView(session: target.session, room: target.room, online: !model.reconnecting) {
                isCurrentFileTarget(target)
            }
        }
    }

    private var memberActionDialogs: some View {
        observedConnection
        .sheet(item: $moveTarget) { target in
            MemberMoveView(model: model, target: target) {
                isSelectedConnection && moveTarget?.id == target.id
            }
        }
        .alert("Confirm Member Action", isPresented: Binding(get: { tabSelected && moderationTarget != nil }, set: { visible in
            if !visible { moderationTarget = nil }
        }), presenting: moderationTarget) { target in
            Button("Cancel", role: .cancel) { }
            Button(target.title, role: .destructive) {
                moderationTarget = nil
                Task { await moderateMember(target) }
            }
        } message: { target in
            target.confirmation
        }
        .alert("Member Action Failed", isPresented: Binding(get: { tabSelected && moderationError != nil }, set: { visible in
            if !visible { moderationError = nil }
        }), presenting: moderationError) { _ in
            Button("OK", role: .cancel) { }
        } message: { error in
            memberActionFailure(error)
        }
        .onChange(of: isSelectedConnection && !model.reconnecting) { _, active in
            if !active {
                moderationTarget = nil
                moderationError = nil
                moveTarget = nil
            }
        }
    }

    #if os(macOS)
    private var memberGroupDialogs: some View {
        memberActionDialogs
        .sheet(item: $banListTarget) { target in
            ServerBanListView(target: target)
        }
        .sheet(item: $memberGroupAssignment) { target in
            MemberGroupAssignmentView(model: model, target: target)
        }
        .onChange(of: tabSelected) { _, selected in
            if !selected {
                memberGroupAssignment = nil
                ownRoomGroupChange = nil
                roomGroupError = nil
                banListTarget = nil
            }
        }
        .alert("Change Your Groups?", isPresented: Binding(get: { tabSelected && ownRoomGroupChange != nil }, set: { visible in
            if !visible { ownRoomGroupChange = nil }
        }), presenting: ownRoomGroupChange) { change in
            Button("Cancel", role: .cancel) { }
            Button("Change Group") {
                ownRoomGroupChange = nil
                Task { await setRoomGroup(change, confirmed: true) }
            }
        } message: { change in
            Text("Switch your room group to \(change.group.name)? This may change your permissions in this room.")
        }
        .alert("Couldn’t Change Group", isPresented: Binding(get: { tabSelected && roomGroupError != nil }, set: { visible in
            if !visible { roomGroupError = nil }
        }), presenting: roomGroupError) { _ in
            Button("OK", role: .cancel) { }
        } message: { error in
            Text(verbatim: error)
        }
    }
    #endif

    private var showingJoinError: Binding<Bool> {
        Binding {
            tabSelected && model.joinError != nil
        } set: { visible in
            if !visible, tabSelected { model.joinError = nil }
        }
    }

    private func connectionDialogs(_ content: some View) -> some View {
        content
        .sheet(item: $playbackTarget) { target in
            if let member = findMember(target)?.member, let voice = model.audio.voice {
                MemberPlaybackSettings(member: member, voice: voice, model: model)
                    .id(ObjectIdentifier(voice))
            }
        }
        #if os(iOS)
        .modifier(MemberPokeDialog(target: $pokeTarget, isCurrent: isCurrentPokeTarget) { target in
            findMember(target.member)?.member.uid == target.uid
        })
        #else
        .sheet(item: $pokeTarget) { target in
            MemberPokeView(target: target) {
                isCurrentPokeTarget(target)
            } isRecipientAvailable: {
                findMember(target.member)?.member.uid == target.uid
            }
        }
        #endif
        .onChange(of: playbackTarget.flatMap { findMember($0)?.member.clientId }) { _, client in
            if client == nil { playbackTarget = nil }
        }
        .onChange(of: model.reconnecting) { _, reconnecting in
            if reconnecting {
                #if os(macOS)
                memberGroupAssignment = nil
                ownRoomGroupChange = nil
                roomGroupError = nil
                banListTarget = nil
                #endif
                playbackTarget = nil
            }
        }
        .sheet(isPresented: $showingContacts) { LocalContactsView() }
        #if os(iOS)
        .alert("My Identity", isPresented: $showingIdentity, presenting: presentedIdentityUID) { uid in
            Button("Copy UID") {
                guard model.connectedSession != nil, model.identityUID == uid else { return }
                UIPasteboard.general.string = uid
            }
            Button("Done", role: .cancel) {}
        } message: { uid in
            Text(verbatim: uid)
        }
        #else
        .sheet(isPresented: $showingIdentity) {
            VStack(alignment: .leading, spacing: 12) {
                Text("TeamSpeak Identity UID").font(.headline)
                Text(model.identityUID).font(.body.monospaced()).textSelection(.enabled)
                Button("Done") { showingIdentity = false }
            }.padding().presentationDetents([.medium])
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: $showingSettings) {
            AppSettingsView(model: model)
        }
        #endif
        .sheet(item: $offlineMessagesTarget) { target in
            OfflineMessagesView(target: target, recipients: offlineMessageRecipients) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.generation
            }
        }
        .sheet(item: $privilegeKeyTarget) { target in
            PrivilegeKeyView(target: target) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.generation
            }
        }
        .sheet(item: $memberComplaintTarget) { target in
            MemberComplaintView(target: target) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.member.generation
            }
        }
        .sheet(item: $temporaryPasswordsTarget) { target in
            TemporaryPasswordsView(target: target, rooms: model.rooms) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.generation
            }
        }
        #if os(macOS)
        .sheet(item: $serverComplaintsTarget) { target in
            ServerComplaintsView(target: target) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.generation
            }
        }
        .sheet(item: $privilegeKeyManagementTarget) { target in
            PrivilegeKeyManagementView(target: target, rooms: model.rooms) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.generation
            }
        }
        .sheet(item: $serverPropertiesTarget) { target in
            ServerPropertiesView(target: target) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.generation
            }
        }
        #endif
        .sheet(item: $memberPermissionTarget) { target in
            MemberPermissionsView(model: model, target: target)
        }
        .sheet(item: $directPermissionTarget) { target in
            DirectPermissionsView(target: target) {
                isSelectedConnection && model.connectedSession === target.session
                    && model.generation == target.generation
            }
        }
        .onChange(of: isSelectedConnection) { _, selected in
            if !selected {
                offlineMessagesTarget = nil
                privilegeKeyTarget = nil
                memberComplaintTarget = nil
                temporaryPasswordsTarget = nil
                #if os(macOS)
                serverComplaintsTarget = nil
                privilegeKeyManagementTarget = nil
                serverPropertiesTarget = nil
                serverMembersTarget = nil
                #endif
                directPermissionTarget = nil
                memberPermissionTarget = nil
            }
        }
        .onChange(of: model.connectedSession.map(ObjectIdentifier.init)) { _, _ in
            offlineMessagesTarget = nil
            privilegeKeyTarget = nil
            memberComplaintTarget = nil
            temporaryPasswordsTarget = nil
            #if os(macOS)
            serverComplaintsTarget = nil
            privilegeKeyManagementTarget = nil
            serverPropertiesTarget = nil
            serverMembersTarget = nil
            #endif
            directPermissionTarget = nil
            memberPermissionTarget = nil
        }
        .onChange(of: model.generation) { _, generation in
            privilegeKeyTarget = nil
            memberComplaintTarget = nil
            temporaryPasswordsTarget = nil
            #if os(macOS)
            serverComplaintsTarget = nil
            privilegeKeyManagementTarget = nil
            serverPropertiesTarget = nil
            serverMembersTarget = nil
            #endif
            directPermissionTarget = nil
            memberPermissionTarget = nil
            if let offlineMessagesTarget, offlineMessagesTarget.generation != generation {
                self.offlineMessagesTarget = nil
            }
        }
        .alert("Room Password", isPresented: Binding(get: { lockedRoom != nil }, set: { if !$0 { lockedRoom = nil } }), presenting: lockedRoom) { room in
            SecureField("Password", text: $password)
            Button("Join") { join(room, password: password); password = "" }
            Button("Cancel", role: .cancel) { password = "" }
        } message: { Text($0.name) }
        .alert("Couldn’t Change Room Subscription", isPresented: Binding {
            tabSelected && model.subscriptionError != nil
        } set: { visible in
            if !visible { model.subscriptionError = nil }
        }) {
            Button("OK") { model.subscriptionError = nil }
        } message: { Text(model.subscriptionError ?? "") }
        .alert("Couldn’t Join Room", isPresented: showingJoinError) {
            Button("OK") { model.joinError = nil }
        } message: { Text(model.joinError ?? "") }
    }

    #if os(macOS)
    private func serverPermissionDialogs(_ content: some View) -> some View {
        content
            .sheet(item: $serverMembersTarget) { target in
                ServerMembersView(model: model, target: target) {
                    isSelectedConnection && model.connectedSession === target.session
                        && model.generation == target.generation
                }
            }
    }
    #endif

    #if os(macOS)
    private func detailContent(chatAlongside: Bool) -> some View {
        MacDetailSplit(visible: chatAlongside && workspace.showsDetails && selection != nil) {
            if let tabs, workspace.page == .intercom {
                TalkGroupPanel(tabs: tabs)
                    .id(talkPanelID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if workspace.page == .chat {
                ChatView(model: model, selection: $chatSelection, viewRoom: viewChatRoom, writeOffline: writeOffline)
                    .id(model.chatAccount)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                roomDetail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .safeAreaInset(edge: .top, alignment: .leading) {
                        if let previousPanel = workspace.returnPage {
                            Button {
                                showWorkspace(previousPanel)
                            } label: {
                                Label {
                                    if previousPanel == .chat { Text("Text chat") } else { Text("Intercom") }
                                } icon: {
                                    Image(systemName: "chevron.backward")
                                }
                            }
                            .buttonStyle(.borderless).padding(10)
                        }
                    }
            }
        } detail: {
            roomDetail
        }
    }
    #endif

    #if os(iOS)
    private var detailInspector: some View {
        Group {
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Group {
                        if case .member? = selection {
                            Text("Member details")
                        } else {
                            Text(verbatim: selectedDetailTitle)
                        }
                    }
                    .font(.headline).lineLimit(1)
                    Spacer()
                    Button("Close", systemImage: "xmark.circle.fill") { detailsVisible = false }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                        #endif
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                Divider()
                roomDetail
            }
            .frame(width: 328)
            .frame(maxHeight: .infinity)
        }
    }

    #endif

    private func presentSelection() {
        #if os(iOS)
        logPanel = nil
        detailsVisible = true
        if !showsInspector {
            returnToChat = usesCompactNavigation && mobilePage == .chat && compactColumn == .sidebar
            mobilePage = .overview
            pageOpenedFromCompactDetail = false
        }
        #else
        workspace.revealSelection(alongside: detailFitsAlongside)
        #endif
        compactColumn = .detail
    }

    private var hasRoomQuery: Bool {
        !roomQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder private var searchableRoomRows: some View {
        if hasRoomQuery {
            let results = RoomSearchMatch.find(roomQuery, in: model.rooms, generation: model.generation)
            if results.isEmpty {
                Label("No matching rooms or members", systemImage: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            ForEach(results) { result in
                Button {
                    guard isSelectedConnection, result.generation == model.generation, !model.reconnecting else { return }
                    var id = result.roomID
                    if case .member(let member) = result.id {
                        guard let current = findMember(member) else { return }
                        id = current.room.id
                    }
                    guard model.room(id) != nil else { return }
                    dismissRoomSearch()
                    locate(id, select: false)
                    openSidebarDetails(result.id)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: result.name).lineLimit(1)
                            if !result.context.isEmpty {
                                Text(verbatim: result.context).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.head)
                            }
                        }
                    } icon: {
                        Image(systemName: result.id == .room(result.roomID) ? "bubble.left" : "person")
                            .foregroundStyle(.tint)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.reconnecting)
            }
        } else if model.rooms.isEmpty && !model.reconnecting {
            Label("No visible rooms", systemImage: "bubble.left")
                .foregroundStyle(.secondary)
        } else {
            roomRows
        }
    }

    private func dismissRoomSearch() {
        roomQuery = ""
        findingRoom = false
        #if os(iOS)
        sidebarSearchFocused = false
        #endif
    }

    private func sidebar(tiled: Bool = false) -> some View {
        ScrollViewReader { proxy in
            List(selection: sidebarSelection(tiled: tiled)) {
                #if os(macOS)
                if !hasRoomQuery, let connections { connections }
                Section {
                    if model.reconnecting {
                        Label("Reconnecting…", systemImage: "arrow.clockwise")
                            .foregroundStyle(.secondary)
                    } else if showRecovery {
                        Label("Reconnected", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    searchableRoomRows
                } header: {
                    HStack {
                        Text("Rooms")
                        Spacer()
                        roomTreeMenu
                    }
                }
                #else
                if !hasRoomQuery, tiled, let mobileTabs, mobileTabs.showsConnectionSwitcher {
                    MobileServerConnectionsSection(tabs: mobileTabs)
                }
                Section {
                    searchableRoomRows
                } header: {
                    if model.reconnecting {
                        Label("Reconnecting…", systemImage: "arrow.clockwise")
                    } else if tiled && (widePhoneSplit || mobileTabs?.showsConnectionSwitcher == true) {
                        Text("Rooms")
                    }
                }
                #endif
            }
            #if os(macOS)
            .environment(\.sidebarRowSize, roomTreeDensity == .compact ? .small : .medium)
            .environment(\.sidebarMemberHover, onSidebarMemberHover)
            #else
            .environment(\.mobileRoomViewport, roomViewport)
            .trackRoomScrollability(roomViewport)
            #endif
            .contextMenu(forSelectionType: SidebarSelection.self, menu: sidebarContextMenu, primaryAction: hasRoomQuery ? nil : sidebarPrimaryAction)
            #if os(macOS)
            .task(id: sidebarPrioritySpeakerPermission) {
                guard let target = sidebarPrioritySpeakerTarget else { return }
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard target == sidebarPrioritySpeakerTarget else { return }
                await verifyPrioritySpeakerPermission(sidebarPrioritySpeakerPermission, for: target)
            }
            #endif
            .task(id: scrollRequest) {
                #if os(iOS)
                let anchor = roomViewport.anchor
                #endif
                await Task.yield()
                guard !Task.isCancelled, !model.reconnecting else { return }
                if let request = scrollRequest, request.serverKey == model.roomTreeServerKey,
                   let path = RoomNode.path(to: request.room, in: model.rooms),
                   path.dropLast().allSatisfy(isRoomExpanded) {
                    #if os(iOS)
                    if roomViewport.lastReveal != request.nonce {
                        roomViewport.lastReveal = request.nonce
                        proxy.scrollTo(request.room, anchor: .center)
                        return
                    }
                    #else
                    proxy.scrollTo(request.room, anchor: .center)
                    #endif
                }
                #if os(iOS)
                if let anchor, let path = RoomNode.path(to: anchor, in: model.rooms),
                   path.dropLast().allSatisfy(isRoomExpanded) {
                    proxy.scrollTo(anchor, anchor: .top)
                }
                #endif
            }
        }
    }

    private func sidebarSelection(tiled: Bool) -> Binding<SidebarSelection?> {
        if hasRoomQuery { return .constant(nil) }
        #if os(iOS)
        let presentsAuxiliaryPage = !tiled && mobilePage != .overview && !pageOpenedFromCompactDetail
        return Binding(get: { presentsAuxiliaryPage ? nil : selection }, set: { target in
            guard !presentsAuxiliaryPage else { return }
            selection = target
            if tiled && target != nil { presentSelection() }
        })
        #else
        return Binding(get: { selection }, set: { target in
            selection = target
            if target != nil { presentSelection() }
        })
        #endif
    }

    private var roomRows: some View {
        RoomRows(nodes: model.rooms, current: model.currentRoomID, expanded: roomExpansion,
                    audio: model.audio, generation: model.generation, selection: $selection, memberDragScope: memberDragScope) { room in
            #if os(iOS)
            mobileRoomRowMenu(room)
            #endif
        }
    }

    private var memberDragScope: MemberDragScope? {
        #if os(macOS)
        guard tabSelected, !model.reconnecting, !memberMoveInProgress else { return nil }
        return MemberDragScope(targets: memberDragTargets, move: requestMemberMove)
        #else
        nil
        #endif
    }

    #if os(macOS)
    private var sidebarVisibilityButton: some View {
        let hidden = columns == .detailOnly
        let title: LocalizedStringKey = hidden ? "Show Sidebar" : "Hide Sidebar"
        return Button(action: toggleSidebarVisibility) {
            Label(title, systemImage: "sidebar.left")
        }
    }
    private func toggleSidebarVisibility() {
        columns = columns == .detailOnly ? .all : .detailOnly
    }
    #endif

    @ViewBuilder private func contactActions(for member: RoomMember, target: MemberSelection) -> some View {
        if !member.isSelf, let uid = LocalContact.validUID(member.uid) {
            #if os(macOS)
            Menu("Local contacts", systemImage: "person.2") { contactButtons(uid: uid, target: target) }
            #else
            Section("Local contacts") { contactButtons(uid: uid, target: target) }
            #endif
        }
    }

    @ViewBuilder private func contactButtons(uid: String, target: MemberSelection) -> some View {
        let kind = contacts.entries[uid]?.kind
        if kind == .blocked {
            Button("Unblock locally", systemImage: "person.crop.circle") {
                changeContact(nil, uid: uid, target: target)
            }
        } else {
            if kind == .friend {
                Button("Remove friend", systemImage: "person.badge.minus") {
                    changeContact(nil, uid: uid, target: target)
                }
            } else {
                Button("Add friend", systemImage: "person.badge.plus") {
                    changeContact(.friend, uid: uid, target: target)
                }
            }
            Button("Block locally", systemImage: "person.crop.circle.badge.xmark") {
                changeContact(.blocked, uid: uid, target: target)
            }
        }
    }

    private func changeContact(_ kind: LocalContactKind?, uid: String, target: MemberSelection) {
        guard isSelectedConnection, let current = findMember(target)?.member,
              !current.isSelf, current.uid == uid else { return }
        if let kind {
            contacts.set(kind, uid: uid, name: current.name)
        } else {
            contacts.remove(uid: uid)
        }
    }

    private var sidebarPrimaryAction: ((Set<SidebarSelection>) -> Void)? {
        #if os(macOS)
        { items in
            guard items.count == 1, case .room(let id)? = items.first, let room = model.room(id) else { return }
            requestJoin(room)
        }
        #else
        nil
        #endif
    }

    #if os(macOS)
    private var sidebarPrioritySpeakerTarget: MemberSelection? {
        if let sidebarPrioritySpeakerMember, findMember(sidebarPrioritySpeakerMember) != nil {
            return sidebarPrioritySpeakerMember
        }
        if case .member(let member)? = selection { return member }
        return nil
    }

    private var sidebarPrioritySpeakerPermission: PrioritySpeakerPermissionKey? {
        guard let target = sidebarPrioritySpeakerTarget, let member = findMember(target) else { return nil }
        return prioritySpeakerPermissionKey(for: member.member, in: member.room)
    }

    private func onSidebarMemberHover(_ target: MemberSelection) {
        guard let match = findMember(target),
              groupAssignmentKey(for: match.member, in: match.room) != nil ||
                prioritySpeakerPermissionKey(for: match.member, in: match.room) != nil else { return }
        sidebarPrioritySpeakerMember = target
    }
    #endif

    @ViewBuilder private func sidebarContextMenu(_ items: Set<SidebarSelection>) -> some View {
        #if os(macOS)
        if items.isEmpty { roomTreeActions }
        #endif
        if items.count == 1, let item = items.first {
            switch item {
            case .room(let id):
                #if os(macOS)
                if let room = model.room(id) { roomRowActions(room) }
                #endif
            case .member(let target):
                #if os(macOS)
                if let match = findMember(target) {
                    Button("Details", systemImage: "person.crop.circle") { openSidebarDetails(.member(target)) }
                    memberActions(for: match.member, in: match.room, target: target, inContextMenu: true)
                }
                #else
                if let match = findMember(target) {
                    Button("Details", systemImage: "person.crop.circle") { openSidebarDetails(.member(target)) }
                    if match.member.isSelf {
                        Button("Change Nickname", systemImage: "pencil", action: editNickname).disabled(!canEditSelf)
                    } else if let uid = match.member.uid, !uid.isEmpty {
                        privateMessageButton(target)
                        memberPokeAction(match.member, target: target)
                    }
                    memberPlaybackAction(match.member, target: target)
                    if !match.member.isSelf, match.member.databaseId != 0, let session = model.groupPermissionSession {
                        Divider()
                        Menu("Moderation", systemImage: "shield") {
                            memberManagementButtons(.init(member: target, session: session, room: match.room.id),
                                                    name: match.member.name)
                        }
                    }
                }
                #endif
            }
        }
    }

    #if os(iOS)
    @ViewBuilder private func mobileRoomRowMenu(_ room: Room) -> some View {
        Button("Details", systemImage: "info.circle") { openSidebarDetails(.room(room.id)) }
        if room.id != model.currentRoomID { roomJoinAction(room) }
        if !model.reconnecting { roomInvite(room) }
    }
    #endif

    private func openSidebarDetails(_ target: SidebarSelection) {
        guard isSelectedConnection else { return }
        switch target {
        case .room(let id):
            guard model.room(id) != nil else { return }
        case .member(let member):
            guard findMember(member) != nil else { return }
        }
        selection = target
        presentSelection()
    }

    private func privateMessageButton(_ target: MemberSelection) -> some View {
        Button("Private message", systemImage: "bubble.left") {
            if let current = findMember(target)?.member { startPrivateChat(current) }
        }
    }

    @ViewBuilder private func memberPokeAction(_ member: RoomMember, target: MemberSelection) -> some View {
        if !member.isSelf, let uid = member.uid, !uid.isEmpty, let session = model.connectedSession {
            let recipient = MemberPokeTarget(member: target, uid: uid, name: member.name, session: session)
            Button("Poke", systemImage: "hand.tap") {
                guard pokeTarget == nil, isSelectedConnection, model.connectedSession === session,
                      findMember(target)?.member.uid == uid else { return }
                pokeTarget = recipient
            }
        }
    }

    @ViewBuilder private func memberOfflineMessageAction(_ member: RoomMember, target: MemberSelection) -> some View {
        if !member.isSelf, let uid = LocalContact.validUID(member.uid), let session = model.connectedSession {
            Button("Write Offline Message", systemImage: "envelope.badge") {
                guard isSelectedConnection, model.connectedSession === session,
                      let current = findMember(target)?.member, !current.isSelf, current.uid == uid else { return }
                offlineMessagesTarget = .init(session: session, generation: target.generation, account: model.chatAccount,
                                              recipient: .init(uid: uid, name: current.name))
            }
        }
    }

    @ViewBuilder private func memberPlaybackAction(_ member: RoomMember, target: MemberSelection) -> some View {
        if canAdjustMemberPlayback(member) {
            Button("Member Volume…", systemImage: "speaker.wave.2") {
                if findMember(target) != nil { playbackTarget = target }
            }
        }
    }

    private func canAdjustMemberPlayback(_ member: RoomMember) -> Bool {
        !member.isSelf && member.databaseId != 0 && model.audio.voice != nil
    }

    @ViewBuilder private func memberReportAction(_ member: RoomMember, target: MemberSelection) -> some View {
        if !member.isSelf, member.databaseId != 0, let session = model.connectedSession {
            Button("Report Member", systemImage: "flag") {
                guard isSelectedConnection, model.connectedSession === session,
                      let current = findMember(target)?.member, !current.isSelf else { return }
                memberComplaintTarget = .init(member: target, session: session, name: current.name)
            }
        }
    }

    @ViewBuilder private func memberManagementButtons(_ target: MemberGroupAssignmentTarget, name: String) -> some View {
        Button("Move to Room", systemImage: "arrow.right.square") {
            guard isSelectedConnection, target.liveMember(in: model)?.isSelf == false else { return }
            moveTarget = target
        }
        .disabled(moderatingMember || model.reconnecting || (model.rooms.count == 1 && model.rooms.first?.children == nil))
        #if os(macOS)
        Menu("Member Management", systemImage: "person.badge.minus") {
            moderationActions(target, name: name)
            Divider()
            banListButton
        }
        #else
        moderationActions(target, name: name)
        #endif
    }

    @ViewBuilder private func moderationActions(_ target: MemberGroupAssignmentTarget, name: String) -> some View {
        moderationButton(.kickRoom, target: target, name: name)
        moderationButton(.kickServer, target: target, name: name)
        moderationButton(.banOneHour, target: target, name: name)
    }

    private func moderationButton(_ operation: MemberModeration, target: MemberGroupAssignmentTarget, name: String) -> some View {
        let action = MemberModerationTarget(operation: operation, target: target, name: name)
        return Button(action.title, systemImage: action.systemImage, role: .destructive) {
            guard isSelectedConnection else { return }
            moderationTarget = action
        }
        .disabled(moderatingMember || model.reconnecting)
    }

    @MainActor private func moderateMember(_ action: MemberModerationTarget) async {
        let target = action.target
        let member = target.member
        guard isSelectedConnection, !moderatingMember else { return }
        guard target.liveMember(in: model)?.isSelf == false else {
            moderationError = "Member is no longer available"
            return
        }
        moderatingMember = true
        defer { moderatingMember = false }
        let error = await target.session.moderateMember(operation: action.operation, clientId: member.clientID,
                                                         databaseId: member.databaseID, room: target.room,
                                                         generation: member.generation)
        guard isSelectedConnection, model.groupPermissionSession === target.session,
              model.groupPermissionGeneration == member.generation else { return }
        moderationError = error
    }

    @ViewBuilder private func memberPermissionActions(_ member: RoomMember, room: Room,
                                                      assignment: MemberGroupAssignmentTarget) -> some View {
        Button("Effective permissions", systemImage: "checklist") {
            guard isSelectedConnection, assignment.liveMember(in: model) != nil else { return }
            memberPermissionTarget = assignment
        }
        Menu("Edit Permissions", systemImage: "pencil") {
            Button("Member Permissions") {
                guard isSelectedConnection, assignment.liveMember(in: model) != nil else { return }
                directPermissionTarget = .init(session: assignment.session, generation: assignment.member.generation,
                                               subject: .client(databaseId: member.databaseId), name: member.name)
            }
            Button("Room Member Permissions") {
                guard isSelectedConnection, assignment.liveMember(in: model) != nil else { return }
                directPermissionTarget = .init(
                    session: assignment.session, generation: assignment.member.generation,
                    subject: .roomClient(roomId: room.id, databaseId: member.databaseId),
                    name: "\(member.name) · \(room.name)"
                )
            }
        }
    }

    #if os(iOS)
    @ViewBuilder private func phoneMemberCommunication(_ member: RoomMember, target: MemberSelection) -> some View {
        privateMessageButton(target)
        memberPokeAction(member, target: target)
        if let uid = LocalContact.validUID(member.uid) {
            Menu {
                memberOfflineMessageAction(member, target: target)
                contactButtons(uid: uid, target: target)
            } label: {
                Label("More", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
        }
    }

    @ViewBuilder private func mobileMemberActions(for member: RoomMember, in room: Room, target: MemberSelection,
                                                   avatarControls: AvatarControls?) -> some View {
        if isSelectedConnection {
            if canAdjustMemberPlayback(member), let voice = model.audio.voice {
                Section {
                    MemberVolumeRow(member: member, voice: voice, model: model,
                                    editingDetails: playbackTarget != nil) {
                        if findMember(target) != nil { playbackTarget = target }
                    }
                    .id(ObjectIdentifier(voice))
                }
            }
            if member.isSelf {
                Section("Profile") {
                    avatarControls
                    Button("Change Nickname", systemImage: "pencil", action: editNickname).disabled(!canEditSelf)
                }
            } else {
                if member.uid != nil {
                    Section("Communication") {
                        if !isPad {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 16) {
                                    phoneMemberCommunication(member, target: target)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: 12) {
                                    phoneMemberCommunication(member, target: target)
                                }
                            }
                            .labelStyle(.titleAndIcon)
                            .buttonStyle(.borderless)
                        } else {
                            privateMessageButton(target)
                            memberPokeAction(member, target: target)
                            memberOfflineMessageAction(member, target: target)
                        }
                    }
                }
                if isPad { contactActions(for: member, target: target) }
            }
            if canChangeMemberTalkPower(member, in: room)
                || canModifyPrioritySpeaker(member, in: room) || (member.isSelf && canRequestSelfTalkPower) {
                Section("Audio") {
                    if member.isSelf { selfTalkPowerAction }
                    memberTalkPowerAction(member, in: room)
                    prioritySpeakerAction(member, in: room)
                }
            }
            if member.databaseId != 0, let session = model.groupPermissionSession {
                let assignment = MemberGroupAssignmentTarget(member: target, session: session, room: room.id)
                let eligible = groupAssignmentAvailability(for: member, in: room)
                Section("Permissions") {
                    memberPermissionActions(member, room: room, assignment: assignment)
                }
                if !member.isSelf || eligible != nil {
                    Section("Moderation") {
                        if eligible?.server.isEmpty == false {
                            Button("Set Server Group", systemImage: "person.2.badge.gearshape") {
                                openMobileGroupAssignment(assignment, kind: .server)
                            }
                        }
                        if eligible?.room.isEmpty == false {
                            Button("Set Room Group", systemImage: "person.wave.2") {
                                openMobileGroupAssignment(assignment, kind: .room)
                            }
                        }
                        memberReportAction(member, target: target)
                        if !member.isSelf { memberManagementButtons(assignment, name: member.name) }
                    }
                }
            }
        }
    }

    private func openMobileGroupAssignment(_ target: MemberGroupAssignmentTarget, kind: GroupKind) {
        guard isSelectedConnection, let match = target.displayedMember(in: model),
              groupAssignmentAvailability(for: match.member, in: match.room)?.options(kind).isEmpty == false,
              target.liveMember(in: model) != nil else { return }
        mobileGroupAssignment = MobileGroupAssignment(target: target, kind: kind)
    }
    #else
    @ViewBuilder private func memberActions(for member: RoomMember, in room: Room, target: MemberSelection,
                                            inContextMenu: Bool) -> some View {
        if inContextMenu, !member.isSelf {
            if member.uid != nil { privateMessageButton(target) }
            memberPokeAction(member, target: target)
            memberPlaybackAction(member, target: target)
            Divider()
        }
        memberOfflineMessageAction(member, target: target)
        contactActions(for: member, target: target)
        memberTalkPowerAction(member, in: room)
        if inContextMenu { prioritySpeakerAction(member, in: room) }
        memberReportAction(member, target: target)
        if !member.isSelf, member.databaseId != 0, let session = model.groupPermissionSession {
            let target = MemberGroupAssignmentTarget(member: target, session: session, room: room.id)
            Divider()
            memberManagementButtons(target, name: member.name)
        }
        if member.databaseId != 0, let session = model.groupPermissionSession {
            let assignment = MemberGroupAssignmentTarget(member: target, session: session, room: room.id)
            Menu("Groups and Permissions", systemImage: "person.2.badge.gearshape") {
                if let eligible = groupAssignmentAvailability(for: member, in: room) {
                    if !eligible.server.isEmpty {
                        Button("Set Server Group", systemImage: "person.2.badge.gearshape") {
                            guard isSelectedConnection, assignment.liveMember(in: model) != nil,
                                  groupAssignmentAvailability(for: member, in: room)?.server.isEmpty == false else { return }
                            memberGroupAssignment = assignment
                        }
                    }
                    if !eligible.room.isEmpty {
                        roomGroupMenu(for: member, target: assignment, eligible: eligible.room)
                    }
                }
                memberPermissionActions(member, room: room, assignment: assignment)
            }
        }
    }

    private var banListButton: some View {
        Button("Manage Server Bans", systemImage: "hand.raised") {
            guard tabSelected, let session = model.groupPermissionSession else { return }
            banListTarget = ServerBanListTarget(session: session, generation: model.groupPermissionGeneration)
        }
        .disabled(model.reconnecting)
    }

    private func roomGroupMenu(for member: RoomMember, target: MemberGroupAssignmentTarget,
                                  eligible: Set<UInt64>) -> some View {
        Menu("Set Room Group", systemImage: "person.wave.2") {
            let groups = model.roomGroups.filter { eligible.contains($0.id) }
            if let current = member.roomGroup, !groups.contains(where: { $0.id == current.id }) {
                roomGroupItem(current, selected: true, target: target)
            } else if groups.isEmpty {
                Text("No assignable groups.")
            }
            ForEach(groups, id: \.id) { group in
                roomGroupItem(group, selected: member.roomGroup?.id == group.id, target: target)
            }
        }
        .disabled(changingRoomGroup)
    }

    private func roomGroupItem(_ group: ListedGroup, selected: Bool, target: MemberGroupAssignmentTarget) -> some View {
        Toggle(isOn: Binding(get: { selected }, set: { chosen in
            guard chosen else { return }
            Task { await setRoomGroup(RoomGroupChange(target: target, group: group)) }
        })) {
            Text(verbatim: group.name)
        }
        .disabled(selected)
    }

    @MainActor private func setRoomGroup(_ change: RoomGroupChange, confirmed: Bool = false) async {
        let target = change.target
        guard tabSelected, !changingRoomGroup, ownRoomGroupChange == nil,
              model.roomGroups.contains(where: { $0.id == change.group.id }),
              let member = target.liveMember(in: model), member.roomGroup?.id != change.group.id else { return }
        if member.isSelf, !confirmed {
            ownRoomGroupChange = change
            return
        }
        changingRoomGroup = true
        defer { changingRoomGroup = false }
        let selection = target.member
        let options = await target.session.memberGroupAssignmentOptions(kind: .room, clientId: selection.clientID,
                                                                         databaseId: selection.databaseID, room: target.room,
                                                                         generation: selection.generation)
        guard isSelectedConnection, target.liveMember(in: model) != nil else { return }
        guard options.contains(where: { $0.id == change.group.id }) else {
            roomGroupError = String(localized: "Permission denied")
            return
        }
        let response = await target.session.setMemberRoomGroup(group: change.group.id, clientId: selection.clientID,
                                                                   databaseId: selection.databaseID, room: target.room,
                                                                   generation: selection.generation)
        guard model.groupPermissionSession === target.session, model.groupPermissionGeneration == selection.generation else { return }
        roomGroupError = response.error
    }
    #endif

    #if os(macOS)
    private var roomTreeMenu: some View {
        Menu {
            roomTreeActions
        } label: {
            Label("Room list actions", systemImage: "list.bullet")
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Room list actions")
    }
    #endif

    private var roomTreeActions: some View {
        let generation = model.generation
        return Group {
            Button("Create room", systemImage: "plus") {
                guard !model.reconnecting, model.generation == generation else { return }
                editorTarget = RoomEditorTarget(parent: 0, room: nil, generation: generation)
            }
            .disabled(model.reconnecting)
            #if os(macOS)
            banListButton
            #endif
            roomExpansionActions
        }
    }

    @ViewBuilder private func roomSubscriptionMenu(_ room: Room) -> some View {
        if room.id != model.currentRoomID || model.hasSubrooms(room.id) {
            #if os(macOS)
            Menu("Room Subscriptions", systemImage: "eye") { roomSubscriptionActions(room) }
                .disabled(model.reconnecting || model.changingSubscription)
            #else
            Section("Room Subscriptions") { roomSubscriptionActions(room) }
            #endif
        }
    }

    @ViewBuilder private func roomSubscriptionActions(_ room: Room) -> some View {
        let generation = model.generation
        if room.id != model.currentRoomID {
            let title: LocalizedStringKey = room.subscribed ? "Unsubscribe" : "Subscribe"
            Button(title, systemImage: room.subscribed ? "eye.slash" : "eye") {
                model.changeRoomSubscription(room.id, subtree: false, subscribed: !room.subscribed, generation: generation)
            }
            .disabled(model.reconnecting || model.changingSubscription)
        }
        if model.hasSubrooms(room.id) {
            Button("Subscribe to Room and Subrooms", systemImage: "eye") {
                model.changeRoomSubscription(room.id, subtree: true, subscribed: true, generation: generation)
            }
            .disabled(model.reconnecting || model.changingSubscription)
            Button("Unsubscribe from Room and Subrooms", systemImage: "eye.slash") {
                model.changeRoomSubscription(room.id, subtree: true, subscribed: false, generation: generation)
            }
            .disabled(model.reconnecting || model.changingSubscription)
        }
    }

    private func liveRoom(_ id: UInt64, generation: UInt64) -> Room? {
        guard !model.reconnecting, model.generation == generation else { return nil }
        return model.room(id)
    }

    @ViewBuilder private func roomJoinAction(_ room: Room) -> some View {
        if room.id != model.currentRoomID {
            let generation = model.generation
            Button("Join Room", systemImage: "arrow.right.circle") {
                if let current = liveRoom(room.id, generation: generation) { requestJoin(current) }
            }
            .disabled(model.joining || model.reconnecting)
        }
    }

    private func roomFilesAction(_ room: Room) -> some View {
        let generation = model.generation
        return Button("Open room files", systemImage: "folder") {
            if let current = liveRoom(room.id, generation: generation) { openRoomFiles(current) }
        }
        .disabled(model.reconnecting || model.fileSession == nil)
    }

    @ViewBuilder private func roomManagementActions(_ room: Room) -> some View {
        let generation = model.generation
        Button("Edit room", systemImage: "pencil") {
            guard let current = liveRoom(room.id, generation: generation) else { return }
            editorTarget = RoomEditorTarget(parent: current.parent, room: current, generation: generation)
        }
        .disabled(model.reconnecting)
        Button("Create subroom", systemImage: "plus.rectangle.on.folder") {
            guard let current = liveRoom(room.id, generation: generation) else { return }
            editorTarget = RoomEditorTarget(parent: current.id, room: nil, generation: generation)
        }
        .disabled(model.reconnecting)
        Button("Move room", systemImage: "folder.badge.arrow.forward") {
            guard let current = liveRoom(room.id, generation: generation) else { return }
            roomPlacement = RoomActionTarget(room: current, generation: generation)
        }
        .disabled(model.reconnecting)
        Button("Room Permissions", systemImage: "checklist") {
            guard isSelectedConnection, let current = liveRoom(room.id, generation: generation),
                  let session = model.connectedSession else { return }
            directPermissionTarget = .init(session: session, generation: generation,
                                           subject: .room(roomId: current.id), name: current.name)
        }
        .disabled(model.reconnecting || model.connectedSession == nil)
        #if os(macOS)
        Divider()
        #endif
        roomDeleteAction(room)
    }

    private func roomDeleteAction(_ room: Room) -> some View {
        let generation = model.generation
        return Button("Delete room", systemImage: "trash", role: .destructive) {
            guard let current = liveRoom(room.id, generation: generation) else { return }
            roomDeletion = RoomActionTarget(room: current, generation: generation)
        }
        .disabled(model.reconnecting)
    }

    #if os(macOS)
    @ViewBuilder private func roomRowActions(_ room: Room) -> some View {
        roomJoinAction(room)
        if !model.reconnecting { roomInvite(room) }
        roomFilesAction(room)
        roomSubscriptionMenu(room)
        Divider()
        Menu("Room Management", systemImage: "gearshape") {
            roomManagementActions(room)
        }
    }
    #endif

    @ViewBuilder private var inviteFeedback: some View {
        if let receipt = copiedInvite, isSelectedConnection {
            Label(receipt.message, systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .lineLimit(2)
                .padding(.vertical, 9).padding(.horizontal, 14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
                .allowsHitTesting(false)
                .task(id: receipt.id) {
                    AccessibilityNotification.Announcement(receipt.message).post()
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    if copiedInvite?.id == receipt.id { copiedInvite = nil }
                }
        }
    }

    private func roomInvite(_ room: Room, currentOnly: Bool = false) -> some View {
        let generation = model.generation
        return ServerInviteCopyButton(address: model.address, room: room) { url in
            guard isSelectedConnection, model.connectedSession != nil,
                  !currentOnly || model.currentRoomID == room.id,
                  let target = liveRoom(room.id, generation: generation) else { return }
            ServerInviteCopyButton.copy(url)
            copiedInvite = InviteReceipt(message: String(localized: "Invite copied for \(target.name)"))
        }
    }

    private func copyServerInvite(_ url: URL) {
        guard isSelectedConnection, model.connectedSession != nil,
              url == ServerInvite.shareURL(address: model.address) else { return }
        ServerInviteCopyButton.copy(url)
        copiedInvite = InviteReceipt(message: String(localized: "Server invite copied"))
    }

    #if os(iOS)
    private func connectionTitleLimit(_ width: CGFloat, back: Bool) -> CGFloat {
        guard !isPad else { return 176 }
        // Allow for the glass margins and item spacing as well as each tap target.
        let reserved: CGFloat = 192 + (back ? 60 : 0) + (pendingPokes == nil ? 0 : 60)
        return max(64, min(176, width - reserved))
    }

    private var phoneActionsPlacement: ToolbarItemPlacement {
        if #available(iOS 27.0, *) { .topBarPinnedTrailing }
        else { .topBarTrailing }
    }

    @ToolbarContentBuilder private func mobileActions(vertical: Bool, column: NavigationSplitViewColumn) -> some ToolbarContent {
        let inbox = column == compactColumn ? pendingPokes : nil
        if isPad, let inbox {
            ToolbarItem(placement: .topBarLeading) { PokeToolbarButton(inbox: inbox, wide: false) }
        }
        if !vertical && !isPad {
            // Pinned trailing has one slot on compact navigation bars.
            ToolbarItem(placement: phoneActionsPlacement) {
                HStack(spacing: 0) {
                    if let inbox { PokeToolbarButton(inbox: inbox, wide: false) }
                    if let mobileTabs { GlobalAwayButton(tabs: mobileTabs) }
                    Menu { moreActions() } label: {
                        Label("More", systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                }
                .fixedSize()
            }
        } else if #available(iOS 27.0, *) {
            if let mobileTabs {
                ToolbarItemGroup(placement: vertical ? .primaryAction : .topBarPinnedTrailing) {
                    if !isPad, let inbox { PokeToolbarButton(inbox: inbox, wide: false) }
                    GlobalAwayButton(tabs: mobileTabs)
                }
            }
            if column == .detail {
                ToolbarItem(placement: .topBarTrailing) { mobileDetailRoomActions }
            }
            ToolbarOverflowMenu { moreActions() }
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
                if !isPad, let inbox { PokeToolbarButton(inbox: inbox, wide: false) }
                if let mobileTabs { GlobalAwayButton(tabs: mobileTabs) }
                if column == .detail { mobileDetailRoomActions }
                Menu {
                    moreActions()
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
    }
    #else
    @ToolbarContentBuilder private var regularActions: some ToolbarContent {
        // Keep the trailing controls anchored when a poke arrives or the inspector changes width.
        if let inbox = pendingPokes {
            ToolbarItem(placement: .primaryAction) { PokeToolbarButton(inbox: inbox, wide: true) }
        }
        ToolbarItem(placement: .primaryAction) {
            Picker("View", selection: Binding(get: { workspace.page }, set: showWorkspace)) {
                Label("Rooms", systemImage: "rectangle.3.group")
                    .help("Rooms").tag(MacServerWorkspace.Page.rooms)
                Label("Text chat", systemImage: model.unreadChat ? "text.bubble.fill" : "text.bubble")
                    .accessibilityValue(Text("\(model.unreadChatCount) unread messages"))
                    .help("Text chat").tag(MacServerWorkspace.Page.chat)
                if tabs != nil {
                    Label("Intercom", systemImage: "antenna.radiowaves.left.and.right")
                        .help("Intercom").tag(MacServerWorkspace.Page.intercom)
                }
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .labelsHidden()
            .accessibilityIdentifier("server-workspace")
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItemGroup(placement: .primaryAction) {
            let available = detailFitsAlongside && workspace.page != .rooms && selection != nil
            Toggle(isOn: Binding(get: { available && workspace.showsDetails }, set: { workspace.showsDetails = $0 })) {
                Label("Details", systemImage: "sidebar.right")
            }
            .toggleStyle(.button)
            .disabled(!available)
            .help(available && workspace.showsDetails ? Text("Hide Details") : Text("Show Details"))
            if let tabs { ServerLogToolbarButton(tabs: tabs) }
        }
        if let tabs {
            if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
            ToolbarItemGroup(placement: .primaryAction) {
                GlobalAwayButton(tabs: tabs)
                NewConnectionToolbarButton(tabs: tabs)
            }
        }
    }
    #endif

    #if os(iOS)
    private var mobileDetailRoomActions: some View {
        mobileRoomActionsMenu
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("mobile-detail-room-actions")
    }

    private var mobileRoomActionsMenu: some View {
        Menu("Room actions", systemImage: "list.bullet") { roomTreeActions }
    }
    #endif

    private func saveCurrentBookmark() {
        guard isSelectedConnection, !model.address.isEmpty else { return }
        let bookmark = ServerBookmark(name: model.server, address: model.address, nickname: model.nickname,
                                      identity: .init(uid: model.submittedIdentityUID))
        savingConnectionBookmark = BookmarkEdit(bookmark: bookmark, login: model.login.withoutInvitePrivilegeKey)
    }

    private func showUsePrivilegeKey() {
        guard isSelectedConnection, let session = model.connectedSession else { return }
        privilegeKeyTarget = .init(session: session, generation: model.generation, server: model.server)
    }

    private func showTemporaryPasswords() {
        guard isSelectedConnection, let session = model.connectedSession else { return }
        temporaryPasswordsTarget = .init(session: session, generation: model.generation, server: model.server)
    }

    private func viewChatRoom(_ id: UInt64) {
        guard isSelectedConnection, model.room(id) != nil else { return }
        locate(id, select: false)
        openSidebarDetails(.room(id))
    }

    private func writeOffline(uid: String, name: String) {
        guard isSelectedConnection, let session = model.connectedSession,
              LocalContact.validUID(uid) != nil, !model.canSendChat(.direct(uid: uid)) else { return }
        offlineMessagesTarget = .init(session: session, generation: model.generation, account: model.chatAccount,
                                      recipient: .init(uid: uid, name: name))
    }

    private func showOfflineMessages() {
        guard isSelectedConnection, let session = model.connectedSession else { return }
        offlineMessagesTarget = .init(session: session, generation: model.generation, account: model.chatAccount)
    }

    #if os(iOS)
    @ViewBuilder private func moreActions() -> some View {
        Button("Show current room", systemImage: "person.wave.2", action: revealCurrent)
        if model.connectedSession != nil, ServerInvite.shareURL(address: model.address) != nil {
            Menu("Invite", systemImage: "link") {
                ServerInviteCopyButton(address: model.address, perform: copyServerInvite)
                if let room = model.currentRoom { roomInvite(room, currentOnly: true) }
            }
        }
        Section {
            Menu("Bookmarks", systemImage: "bookmark") {
                Button("Save current connection as bookmark", systemImage: "bookmark.fill", action: saveCurrentBookmark)
                Button("Manage bookmarks", systemImage: "bookmark", action: { showingBookmarkManager = true })
                if let mobileTabs {
                    Divider()
                    BookmarkConnectionMenuItems(connect: mobileTabs.connect(to:))
                }
            }
            Menu("My Profile", systemImage: "person.crop.circle") {
                Button("Change Nickname", systemImage: "pencil", action: editNickname)
                    .disabled(!canEditSelf)
                Button("My Identity", systemImage: "person.text.rectangle") {
                    guard model.connectedSession != nil, !model.identityUID.isEmpty else { return }
                    presentedIdentityUID = model.identityUID
                    showingIdentity = true
                }
                .disabled(model.connectedSession == nil || model.identityUID.isEmpty)
                selfTalkPowerAction
            }
            Button("Local contacts", systemImage: "person.2") { showingContacts = true }
            Button("Offline Messages", systemImage: "envelope", action: showOfflineMessages)
                .disabled(model.connectedSession == nil)
        }
        Section {
            if model.connectedSession != nil {
                Menu("Server", systemImage: "server.rack") {
                    Button("Server Management", systemImage: "server.rack") {
                        guard isSelectedConnection, let session = model.connectedSession else { return }
                        mobileManagementTarget = .init(session: session, generation: model.generation)
                    }
                    if isPad && !showsInspector {
                        Button("Server log", systemImage: "list.bullet.rectangle", action: toggleLog)
                    }
                    Button("Use Privilege Key", systemImage: "key", action: showUsePrivilegeKey)
                    Button("Temporary Server Passwords", systemImage: "clock", action: showTemporaryPasswords)
                }
            }
            if isPad || widePhoneSplit || mobileTabs == nil {
                Button("Disconnect", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    if let mobileTabs { mobileTabs.disconnect(model) } else { model.disconnect() }
                }
            }
        }
        Section {
            Button("Settings", systemImage: "gearshape") { showingSettings = true }
            Button("Client diagnostics", systemImage: "list.bullet.rectangle") { showingClientDiagnostics = true }
        }
    }
    #endif

    #if os(macOS)
    private var macConnectionMenu: MacConnectionMenu {
        MacConnectionMenu(
            enabled: Set(MacConnectionMenu.Action.allCases.filter(canPerformMacMenuAction)),
            hasTalkPowerRequest: selfMember?.talkPowerRequest != nil,
            run: performMacMenuAction
        )
    }

    private func canPerformMacMenuAction(_ action: MacConnectionMenu.Action) -> Bool {
        guard isSelectedConnection else { return false }
        switch action {
        case .showOverview, .findRoom: return true
        case .showCurrentRoom: return model.currentRoomID != nil
        case .changeNickname: return canEditSelf
        case .talkPower: return canRequestSelfTalkPower && !talkPowerChanging && !model.joining
        case .localContacts, .myIdentity, .showChat, .toggleSidebar: return true
        case .showIntercom: return tabs != nil
        case .saveBookmark: return !model.address.isEmpty
        case .copyServerInvite:
            return model.connectedSession != nil && ServerInvite.shareURL(address: model.address) != nil
        case .usePrivilegeKey, .temporaryPasswords, .serverProperties, .serverMembers,
             .managePrivilegeKeys, .serverComplaints, .offlineMessages:
            return model.connectedSession != nil
        }
    }

    private func performMacMenuAction(_ action: MacConnectionMenu.Action) {
        guard canPerformMacMenuAction(action) else { return }
        let session = model.connectedSession
        switch action {
        case .showOverview:
            showWorkspace(.rooms)
            if selection == nil { revealCurrent() }
        case .findRoom:
            columns = .all
            findingRoom = true
        case .showCurrentRoom: revealCurrent()
        case .changeNickname: editNickname()
        case .talkPower: toggleSelfTalkPowerRequest()
        case .localContacts: showingContacts = true
        case .myIdentity: showingIdentity = true
        case .usePrivilegeKey: showUsePrivilegeKey()
        case .temporaryPasswords: showTemporaryPasswords()
        case .serverProperties:
            if let session { serverPropertiesTarget = .init(session: session, generation: model.generation) }
        case .serverMembers:
            if let session { serverMembersTarget = .init(session: session, generation: model.generation) }
        case .managePrivilegeKeys:
            if let session {
                privilegeKeyManagementTarget = .init(session: session, generation: model.generation, server: model.server)
            }
        case .serverComplaints:
            if let session {
                serverComplaintsTarget = .init(session: session, generation: model.generation, server: model.server)
            }
        case .saveBookmark: saveCurrentBookmark()
        case .copyServerInvite:
            if let url = ServerInvite.shareURL(address: model.address) { copyServerInvite(url) }
        case .offlineMessages: showOfflineMessages()
        case .showChat: showWorkspace(.chat)
        case .showIntercom: showWorkspace(.intercom)
        case .toggleSidebar: toggleSidebarVisibility()
        }
    }

    private func showWorkspace(_ page: MacServerWorkspace.Page) {
        workspace.select(page)
        compactColumn = .detail
    }
    #endif

    @ViewBuilder private var roomDetail: some View {
        if case .member(let target)? = selection, let result = findMember(target) {
            let inheritedSource = inheritedGroupSource(for: result.member, in: result.room)
            let canRequestDetails = tabSelected && model.groupPermissionSession != nil && target.databaseID != 0
            #if os(iOS)
            let prioritySpeakerPermission = mobileGroupAssignment == nil
                ? prioritySpeakerPermissionKey(for: result.member, in: result.room) : nil
            #endif
            let avatarControls = (isSelectedConnection && result.member.isSelf) ? model.connectedSession.map {
                AvatarControls(session: $0, generation: model.generation, hasAvatar: result.member.avatarRevision != nil)
            } : nil
            ServerMemberDetails(member: result.member, room: result.room.name, inheritedGroupSource: inheritedSource,
                                avatarControls: avatarControls) {
                #if os(iOS)
                mobileMemberActions(for: result.member, in: result.room, target: target, avatarControls: avatarControls)
                #else
                if isSelectedConnection && !result.member.isSelf {
                    HStack {
                        if result.member.uid != nil { privateMessageButton(target) }
                        memberPokeAction(result.member, target: target)
                        Spacer(minLength: 4)
                        Menu {
                            memberActions(for: result.member, in: result.room, target: target, inContextMenu: false)
                        } label: {
                            Label("Member actions", systemImage: "ellipsis.circle")
                        }
                        .labelStyle(.iconOnly).menuIndicator(.hidden).fixedSize().help("Member actions")
                    }
                    if canAdjustMemberPlayback(result.member), let voice = model.audio.voice {
                        MemberVolumeRow(member: result.member, voice: voice, model: model,
                                        editingDetails: playbackTarget != nil) {
                            if findMember(target) != nil { playbackTarget = target }
                        }
                        .id(ObjectIdentifier(voice))
                    }
                }
                #endif
            }
                .id(target)
                #if os(iOS)
                .task(id: prioritySpeakerPermission) {
                    await verifyPrioritySpeakerPermission(prioritySpeakerPermission, for: target)
                }
                .onDisappear {
                    if verifiedPrioritySpeakerPermission == prioritySpeakerPermission { verifiedPrioritySpeakerPermission = nil }
                }
                #endif
                .task(id: canRequestDetails ? target : nil) {
                    guard canRequestDetails, !Task.isCancelled, selection == .member(target),
                          findMember(target) != nil, let session = model.groupPermissionSession else { return }
                    session.requestMemberDetails(clientId: target.clientID, databaseId: target.databaseID,
                                                 generation: target.generation)
                }
        } else if let room = selectedRoom {
            Form {
                #if os(iOS)
                Section("Room actions") {
                    if model.currentRoomID == room.id {
                        Label("Current Room", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        roomJoinAction(room)
                    }
                    roomFilesAction(room)
                    if !model.reconnecting { roomInvite(room) }
                }
                roomSubscriptionMenu(room)
                Section("Room Management") { roomManagementActions(room) }
                #else
                Section {
                    Label { Text(verbatim: room.name).textSelection(.enabled) } icon: {
                        Image(systemName: "bubble.left")
                    }.font(.title2.weight(.semibold)).padding(.vertical, 4)
                    HStack {
                        if model.currentRoomID == room.id {
                            Label("Current Room", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                        } else {
                            Button("Join Room") { requestJoin(room) }
                                .buttonStyle(.borderedProminent).disabled(model.joining || model.reconnecting)
                        }
                        Spacer(minLength: 4)
                        Button("Room files", systemImage: "folder") { openRoomFiles(room) }
                            .disabled(model.reconnecting || model.fileSession == nil)
                    }
                    if !model.reconnecting { roomInvite(room) }
                    roomSubscriptionMenu(room)
                }
                #endif
                if let topic = room.topic, !topic.isEmpty {
                    Section("Room topic") { Text(verbatim: topic).textSelection(.enabled) }
                }
                RoomDescription(model: model, room: room).id(room.id)
                DisclosureGroup("Room info") {
                    LabeledContent("Audio codec", value: room.codec.replacingOccurrences(of: "Opus", with: "Opus "))
                    if !room.audioSupported { Label("Audio unavailable for this codec", systemImage: "speaker.slash") }
                    LabeledContent("Room type", value: NSLocalizedString(room.kind, comment: "Room type"))
                    if let power = room.neededTalkPower, power != 0 {
                        LabeledContent("Required talk power") { Text(power, format: .number) }
                    }
                    LabeledContent("Subscription") {
                        if room.subscribed || model.currentRoomID == room.id {
                            Text("Subscribed")
                        } else {
                            Text("Not subscribed")
                        }
                    }
                    LabeledContent("Maximum clients") {
                        switch room.capacity {
                        case .unlimited: Text("Unlimited")
                        case .limited(let maximum): Text(maximum, format: .number)
                        case nil: Text("Unknown")
                        }
                    }
                }
            }.formStyle(.grouped)
            #if os(macOS)
            .frame(maxWidth: 720)
            #endif
        } else {
            ContentUnavailableView("Select a room", systemImage: "bubble.left.and.bubble.right")
        }
    }

    private func inheritedGroupSource(for member: RoomMember, in room: Room) -> String? {
        guard member.roomGroup != nil, let source = member.inheritedRoomGroupFrom, source != 0, source != room.id else { return nil }
        return model.room(source)?.name ?? "#\(source)"
    }

    private var selectedRoom: Room? {
        guard case .room(let id)? = selection else { return nil }
        return model.room(id)
    }

    private var selectedMember: (member: RoomMember, room: Room)? {
        guard case .member(let target)? = selection else { return nil }
        return findMember(target)
    }

    private func findMember(_ target: MemberSelection) -> (member: RoomMember, room: Room)? {
        guard target.generation == model.generation else { return nil }
        return target.find(in: model.rooms)
    }

    private func startPrivateChat(_ member: RoomMember) {
        guard let peer = model.openPrivateChat(member) else { return }
        showChat(peer)
    }

    private func showChat(_ conversation: ChatConversation) {
        chatSelection = conversation
        #if os(macOS)
        showWorkspace(.chat)
        #else
        mobilePage = .chat
        pageOpenedFromCompactDetail = usesCompactNavigation && compactColumn == .detail
        #endif
    }

    private var location: Location {
        Location(
            serverKey: model.roomTreeServerKey,
            path: model.currentRoomID.flatMap { RoomNode.path(to: $0, in: model.rooms) },
            retrying: model.reconnecting
        )
    }

    private func isRoomExpanded(_ id: UInt64) -> Bool {
        savedExpansion.contains(id) || revealedRooms.contains(id)
    }

    private func roomExpansion(_ id: UInt64) -> Binding<Bool> {
        let key = expansionServerKey
        return Binding(get: { isRoomExpanded(id) }, set: { open in
            guard key == expansionServerKey, key == model.roomTreeServerKey,
                  open != isRoomExpanded(id), model.room(id) != nil else { return }
            revealedRooms.remove(id)
            savedExpansion.setOpen(open, for: id)
            saveExpansion(for: key)
        })
    }

    private var roomExpansionActions: some View {
        let key = expansionServerKey
        return Section {
            Button("Expand All Rooms", systemImage: "chevron.down") {
                guard key == expansionServerKey, key == model.roomTreeServerKey else { return }
                savedExpansion = RoomExpansion()
                revealedRooms.removeAll()
                saveExpansion(for: key)
            }
            Button("Collapse All Rooms", systemImage: "chevron.up") {
                guard key == expansionServerKey, key == model.roomTreeServerKey else { return }
                savedExpansion = RoomExpansion(defaultOpen: false)
                revealedRooms.removeAll()
                scrollRequest = nil
                saveExpansion(for: key)
            }
        }
    }

    private func saveExpansion(for key: String?) {
        if let key { model.saveRoomExpansion(savedExpansion, for: key) }
    }

    private func updateLocation(_ location: Location, followingReconnect: Bool) {
        guard !location.retrying else { return }
        if expansionServerKey != location.serverKey {
            dismissRoomSearch()
            expansionServerKey = location.serverKey
            savedExpansion = location.serverKey.flatMap { model.savedRoomExpansion(for: $0) } ?? RoomExpansion()
            revealedRooms = []
            confirmedRoom = nil
            scrollRequest = nil
            #if os(iOS)
            roomViewport.reset()
            #endif
        }
        guard let path = location.path, let id = path.last, id != confirmedRoom else { return }
        let previous = confirmedRoom
        confirmedRoom = id
        let keepBrowsing = followingReconnect && previous != nil && selection != previous.map(SidebarSelection.room) && selectedRoom != nil
        #if os(iOS)
        let showingRoomList = usesCompactNavigation && compactColumn == .sidebar
        #else
        let showingRoomList = false
        #endif
        locate(id, select: !keepBrowsing && !showingRoomList)
    }

    private func locate(_ id: UInt64, select: Bool = true) {
        guard let path = RoomNode.path(to: id, in: model.rooms) else { return }
        revealedRooms.formUnion(path)
        if select { selection = .room(id) }
        scrollRequest = RoomScrollRequest(serverKey: expansionServerKey, room: id)
    }

    private func revealCurrent() {
        guard let id = model.currentRoomID else { return }
        dismissRoomSearch()
        #if os(macOS)
        columns = .all
        showWorkspace(.rooms)
        #else
        returnToChat = false
        mobilePage = .overview
        pageOpenedFromCompactDetail = false
        if usesCompactNavigation {
            showRoomList(at: id)
            return
        }
        #endif
        locate(id)
        compactColumn = .detail
    }

    private func requestJoin(_ room: Room) {
        guard model.currentRoomID != room.id, !model.joining, !model.reconnecting else { return }
        if room.passwordRequired { password = ""; lockedRoom = room }
        else { join(room) }
    }

    private func join(_ room: Room, password: String = "") {
        #if os(iOS)
        model.join(room, password: password) {
            guard isSelectedConnection, usesCompactNavigation, selection == .room(room.id),
                  mobilePage == .overview else { return }
            showRoomList(at: room.id)
        }
        #else
        model.join(room, password: password)
        #endif
    }

    #if os(iOS)
    private func showRoomList(at room: UInt64) {
        selection = nil
        compactColumn = .sidebar
        locate(room, select: false)
    }
    #endif

    private var selfMember: RoomMember? {
        model.currentRoom?.memberDetails.first(where: \.isSelf)
    }

    private var serverTabs: ServerTabs? {
        #if os(macOS)
        tabs
        #else
        mobileTabs
        #endif
    }

    private var isSelectedConnection: Bool {
        return tabSelected && (serverTabs == nil || serverTabs?.selected.model === model)
    }

    private var offlineMessageRecipients: [String: String] {
        var names: [String: String] = [:]
        for (conversation, thread) in model.chat.threads {
            if case .direct(let uid) = conversation, let name = thread.name {
                names[uid] = name
            }
        }
        func addMembers(_ nodes: [RoomNode]) {
            for node in nodes {
                for member in node.room.memberDetails where !member.isSelf {
                    if let uid = member.uid, !uid.isEmpty { names[uid] = member.name }
                }
                if let children = node.children { addMembers(children) }
            }
        }
        addMembers(model.rooms)
        names.removeValue(forKey: model.identityUID)
        return names
    }

    private var canEditSelf: Bool {
        isSelectedConnection && model.connectedSession != nil && selfMember != nil
    }

    private func isCurrentPokeTarget(_ target: MemberPokeTarget) -> Bool {
        pokeTarget?.id == target.id && isSelectedConnection
            && model.connectedSession === target.session && model.generation == target.member.generation
    }

    private func editNickname() {
        guard canEditSelf, let session = model.connectedSession, let member = selfMember else { return }
        nicknameTarget = NicknameEditTarget(session: session, generation: model.generation, nickname: member.name)
    }

    #if os(iOS)
    @ViewBuilder private var selfTalkPowerAction: some View {
        if canRequestSelfTalkPower {
            let requested = selfMember?.talkPowerRequest != nil
            let title: LocalizedStringKey = requested ? "Cancel Talk Power Request" : "Request Talk Power"
            Button(title, systemImage: requested ? "hand.raised.slash" : "hand.raised",
                   action: toggleSelfTalkPowerRequest)
                .disabled(talkPowerChanging || model.joining)
        }
    }
    #endif

    private func toggleSelfTalkPowerRequest() {
        guard canRequestSelfTalkPower, !talkPowerChanging, !model.joining, let member = selfMember,
              let room = model.currentRoom, let session = model.connectedSession else { return }
        let target = TalkPowerTarget(session: session, generation: model.generation, room: room.id)
        guard isCurrentTalkPowerTarget(target) else { return }
        if member.talkPowerRequest != nil {
            performTalkPowerChange(.request(reason: nil), in: target)
        } else {
            talkPowerRequestTarget = target
        }
    }

    private func canChangeMemberTalkPower(_ member: RoomMember, in room: Room) -> Bool {
        !member.isSelf && member.databaseId != 0 && room.id == model.currentRoomID
            && model.connectedSession != nil && (member.uid?.isEmpty == false)
            && (member.talkPowerGranted || member.talkPowerRequest != nil
                || !member.hasTalkPower(required: room.neededTalkPower))
    }

    private var canRequestSelfTalkPower: Bool {
        guard let member = selfMember, let room = model.currentRoom, model.connectedSession != nil else { return false }
        return member.talkPowerRequest != nil || !member.hasTalkPower(required: room.neededTalkPower)
    }

    #if os(iOS)
    private func canModifyPrioritySpeaker(_ member: RoomMember, in room: Room) -> Bool {
        guard let key = prioritySpeakerPermissionKey(for: member, in: room) else { return false }
        return key == verifiedPrioritySpeakerPermission
    }
    #endif

    @ViewBuilder private func memberTalkPowerAction(_ member: RoomMember, in room: Room) -> some View {
        if canChangeMemberTalkPower(member, in: room), let uid = member.uid, let session = model.connectedSession {
            let target = TalkPowerTarget(session: session, generation: model.generation, room: room.id)
            let granted = !member.talkPowerGranted
            let title: LocalizedStringKey = granted ? "Grant Talk Power" : "Revoke Talk Power"
            Button(title, systemImage: granted ? "mic" : "mic.slash") {
                performTalkPowerChange(
                    .member(clientId: member.clientId, databaseId: member.databaseId, uid: uid, granted: granted),
                    in: target
                )
            }
            .disabled(talkPowerChanging || model.joining)
        }
    }

    private func isCurrentTalkPowerTarget(_ target: TalkPowerTarget) -> Bool {
        isSelectedConnection && model.connectedSession === target.session
            && model.generation == target.generation && model.currentRoomID == target.room
    }

    private var groupAssignmentProbe: GroupAssignmentKey? {
        #if os(macOS)
        guard memberGroupAssignment == nil, let target = sidebarPrioritySpeakerTarget,
              let match = findMember(target) else { return nil }
        #else
        guard mobileGroupAssignment == nil, let match = selectedMember else { return nil }
        #endif
        return groupAssignmentKey(for: match.member, in: match.room)
    }

    private func groupAssignmentKey(for member: RoomMember, in room: Room) -> GroupAssignmentKey? {
        guard isSelectedConnection, let actor = selfMember, actor.databaseId != 0, member.databaseId != 0,
              let session = model.groupPermissionSession, let actorRoom = model.currentRoomID,
              let uid = LocalContact.validUID(member.uid) else { return nil }
        return GroupAssignmentKey(session: ObjectIdentifier(session), generation: model.generation,
                                  room: room.id, actorRoom: actorRoom, actor: .init(actor),
                                  recipient: .init(member), recipientUID: uid)
    }

    private func groupAssignmentAvailability(for member: RoomMember, in room: Room) -> GroupAssignmentAvailability? {
        guard let key = groupAssignmentKey(for: member, in: room), verifiedGroupAssignment?.key == key else { return nil }
        return verifiedGroupAssignment
    }

    private func refreshGroupAssignment(_ key: GroupAssignmentKey?) async {
        guard !Task.isCancelled, let key, let session = model.groupPermissionSession,
              ObjectIdentifier(session) == key.session else {
            if !Task.isCancelled { verifiedGroupAssignment = nil }
            return
        }
        #if os(macOS)
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        #endif
        while !Task.isCancelled, groupAssignmentProbe == key {
            let server = await session.memberGroupAssignmentOptions(
                kind: .server, clientId: key.recipient.clientID, databaseId: key.recipient.databaseID,
                room: key.room, generation: key.generation
            )
            guard !Task.isCancelled, groupAssignmentProbe == key else { return }
            let room = await session.memberGroupAssignmentOptions(
                kind: .room, clientId: key.recipient.clientID, databaseId: key.recipient.databaseID,
                room: key.room, generation: key.generation
            )
            guard !Task.isCancelled, groupAssignmentProbe == key else { return }
            let snapshot = GroupAssignmentAvailability(key: key, server: Set(server.map(\.id)), room: Set(room.map(\.id)))
            verifiedGroupAssignment = snapshot.server.isEmpty && snapshot.room.isEmpty ? nil : snapshot
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func prioritySpeakerPermissionKey(for member: RoomMember, in room: Room) -> PrioritySpeakerPermissionKey? {
        guard isSelectedConnection, !model.joining, room.id == model.currentRoomID,
              let session = model.connectedSession, let actor = selfMember, actor.databaseId != 0,
              member.databaseId != 0, let uid = LocalContact.validUID(member.uid) else { return nil }
        return .init(session: ObjectIdentifier(session), generation: model.generation, room: room.id,
                     actor: .init(actor), recipient: .init(member), recipientUID: uid)
    }

    private func verifyPrioritySpeakerPermission(_ key: PrioritySpeakerPermissionKey?, for target: MemberSelection) async {
        guard !Task.isCancelled else { return }
        verifiedPrioritySpeakerPermission = nil
        guard let key, isPrioritySpeakerVerificationTarget(target), let session = model.connectedSession,
              ObjectIdentifier(session) == key.session else { return }
        while !Task.isCancelled {
            if checkingPrioritySpeakerPermission || talkPowerChanging {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                continue
            }
            checkingPrioritySpeakerPermission = true
            let allowed = await session.canChangePrioritySpeaker(clientId: key.recipient.clientID,
                                                                 databaseId: key.recipient.databaseID,
                                                                 room: key.room, generation: key.generation)
            checkingPrioritySpeakerPermission = false
            guard !Task.isCancelled, isPrioritySpeakerVerificationTarget(target), let current = findMember(target),
                  prioritySpeakerPermissionKey(for: current.member, in: current.room) == key else { return }
            verifiedPrioritySpeakerPermission = allowed ? key : nil
            guard allowed else { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func isPrioritySpeakerVerificationTarget(_ target: MemberSelection) -> Bool {
        #if os(macOS)
        sidebarPrioritySpeakerTarget == target
        #else
        selection == .member(target)
        #endif
    }

    @ViewBuilder private func prioritySpeakerAction(_ member: RoomMember, in room: Room) -> some View {
        if let key = prioritySpeakerPermissionKey(for: member, in: room),
           key == verifiedPrioritySpeakerPermission, let session = model.connectedSession {
            let target = TalkPowerTarget(session: session, generation: model.generation, room: room.id)
            let enabled = !member.prioritySpeaker
            let title: LocalizedStringKey = enabled ? "Make Priority Speaker" : "Remove Priority Speaker"
            Button(title, systemImage: enabled ? "megaphone" : "megaphone.fill") {
                Task {
                    guard let currentRoom = model.currentRoom,
                          let current = currentRoom.memberDetails.first(where: { $0.clientId == key.recipient.clientID }),
                          current.prioritySpeaker != enabled,
                          prioritySpeakerPermissionKey(for: current, in: currentRoom) == key,
                          verifiedPrioritySpeakerPermission == key, !checkingPrioritySpeakerPermission else { return }
                    let failure = await changeTalkPower(
                        .prioritySpeaker(clientId: key.recipient.clientID, databaseId: key.recipient.databaseID,
                                         uid: key.recipientUID, enabled: enabled),
                        in: target, verifying: key
                    )
                    if case .permissionDenied = failure, verifiedPrioritySpeakerPermission == key {
                        verifiedPrioritySpeakerPermission = nil
                    }
                    if isCurrentTalkPowerTarget(target) { prioritySpeakerError = failure }
                }
            }
            .disabled(talkPowerChanging || checkingPrioritySpeakerPermission || model.joining)
        }
    }

    private func performTalkPowerChange(_ change: TalkPowerChange, in target: TalkPowerTarget) {
        Task {
            talkPowerError = nil
            let failure = await changeTalkPower(change, in: target)
            if isCurrentTalkPowerTarget(target) { talkPowerError = failure }
        }
    }

    private func changeTalkPower(_ change: TalkPowerChange, in target: TalkPowerTarget,
                                 verifying prioritySpeakerKey: PrioritySpeakerPermissionKey? = nil) async -> TalkPowerFailure? {
        guard isCurrentTalkPowerTarget(target), !model.joining else { return .interrupted }
        guard !talkPowerChanging else { return .busy }
        talkPowerChanging = true
        defer { talkPowerChanging = false }
        if let key = prioritySpeakerKey {
            let allowed = await target.session.canChangePrioritySpeaker(clientId: key.recipient.clientID,
                                                                         databaseId: key.recipient.databaseID,
                                                                         room: key.room, generation: key.generation)
            guard isCurrentTalkPowerTarget(target), !model.joining, let room = model.currentRoom,
                  let member = room.memberDetails.first(where: { $0.clientId == key.recipient.clientID }),
                  prioritySpeakerPermissionKey(for: member, in: room) == key else { return .interrupted }
            guard allowed else {
                model.audio.signalSound(.permissionDenied)
                return .permissionDenied(permission: nil)
            }
        }
        let failure = await target.session.changeTalkPower(change: change, room: target.room, generation: target.generation)
        if isCurrentTalkPowerTarget(target), case .permissionDenied? = failure { model.audio.signalSound(.permissionDenied) }
        return failure
    }

    private func isCurrentFileTarget(_ target: RoomFileTarget) -> Bool {
        #if os(macOS)
        let serverTabs = tabs
        #else
        let serverTabs = mobileTabs
        #endif
        guard fileTarget?.id == target.id,
              serverTabs == nil || serverTabs?.selected.model === model,
              model.fileSession === target.session else { return false }
        return target.session.snapshot().serverKey == target.serverKey
    }

    private func openRoomFiles(_ room: Room) {
        guard tabSelected, !model.reconnecting, let session = model.fileSession else { return }
        fileTarget = RoomFileTarget(room: room, session: session, serverKey: session.snapshot().serverKey)
    }
}

#if os(macOS)
struct MacConnectionMenu {
    enum Action: CaseIterable {
        case findRoom, showCurrentRoom, changeNickname, talkPower
        case localContacts, myIdentity, usePrivilegeKey, temporaryPasswords, serverProperties, serverMembers
        case managePrivilegeKeys, serverComplaints, saveBookmark, copyServerInvite, offlineMessages
        case showOverview, showChat, showIntercom, toggleSidebar
    }

    let enabled: Set<Action>
    let hasTalkPowerRequest: Bool
    let run: @MainActor (Action) -> Void

    func canPerform(_ action: Action) -> Bool { enabled.contains(action) }

    @MainActor func perform(_ action: Action) {
        guard canPerform(action) else { return }
        run(action)
    }
}

private struct MacConnectionMenuKey: FocusedValueKey {
    typealias Value = MacConnectionMenu
}

extension FocusedValues {
    var macConnectionMenu: MacConnectionMenu? {
        get { self[MacConnectionMenuKey.self] }
        set { self[MacConnectionMenuKey.self] = newValue }
    }
}
#endif

private struct PrioritySpeakerPermissionKey: Equatable {
    struct Member: Equatable {
        let clientID: UInt16
        let databaseID: UInt64
        let serverGroupIDs: [UInt64]
        let roomGroupID: UInt64?
        let inheritedRoomGroupFrom: UInt64?

        init(_ member: RoomMember) {
            clientID = member.clientId
            databaseID = member.databaseId
            serverGroupIDs = member.serverGroups.map(\.id).sorted()
            roomGroupID = member.roomGroup?.id
            inheritedRoomGroupFrom = member.inheritedRoomGroupFrom
        }
    }

    let session: ObjectIdentifier
    let generation: UInt64
    let room: UInt64
    let actor: Member
    let recipient: Member
    let recipientUID: String
}

private struct GroupAssignmentKey: Equatable {
    let session: ObjectIdentifier
    let generation: UInt64
    let room: UInt64
    let actorRoom: UInt64
    let actor: PrioritySpeakerPermissionKey.Member
    let recipient: PrioritySpeakerPermissionKey.Member
    let recipientUID: String
}

private struct GroupAssignmentAvailability {
    let key: GroupAssignmentKey
    let server: Set<UInt64>
    let room: Set<UInt64>

    func options(_ kind: GroupKind) -> Set<UInt64> { kind == .server ? server : room }
}

struct AwayReasonForm: View {
    @Environment(\.dismiss) private var dismiss
    private let apply: (String, Bool) -> Void
    @State private var reason: String
    @State private var skipsPrompt = false

    init(reason: String, apply: @escaping (String, Bool) -> Void) {
        self.apply = apply
        _reason = State(initialValue: reason)
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            Form { fields }
                .navigationTitle("Away Status")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { cancel }
                    ToolbarItem(placement: .confirmationAction) { confirm }
                }
        }
        .presentationDetents([.height(280), .large])
        #else
        VStack(alignment: .leading, spacing: 16) {
            Text("Away Status").font(.headline)
            Form { fields }
            HStack {
                Spacer()
                cancel
                confirm
            }
        }
        .padding(20)
        .frame(width: 404)
        #endif
    }

    @ViewBuilder private var fields: some View {
        TextField("Away reason (optional)", text: $reason)
        Toggle("Don’t ask again", isOn: $skipsPrompt)
    }

    private var cancel: some View {
        Button("Cancel", role: .cancel) { dismiss() }
            .keyboardShortcut(.cancelAction)
    }

    private var confirm: some View {
        Button("Set Away") { apply(reason, skipsPrompt) }
            .keyboardShortcut(.defaultAction)
    }
}

private struct RoomDescription: View {
    @ObservedObject var model: ServerModel
    let room: Room
    @State private var loadError: String?
    @State private var loading = false

    var body: some View {
        Section("Room description") {
            if let description = room.description {
                if description.isEmpty {
                    Text("No room description").foregroundStyle(.secondary)
                } else {
                    Text(verbatim: description).textSelection(.enabled)
                }
            } else if let loadError {
                Text(loadError).foregroundStyle(.secondary)
                Button("Retry") { Task { await load() } }
                    .disabled(loading || model.reconnecting)
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Loading room description")
            }
        }
        .task(id: room.description == nil && !model.reconnecting) {
            if room.description == nil && !model.reconnecting { await load() }
        }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        loadError = nil
        defer { loading = false }
        loadError = await model.readRoomDescription(room.id)
    }
}


#if os(iOS)
private struct HostMessageDialog: View {
    let prompt: HostMessagePrompt
    let confirm: (Bool) -> Void
    @State private var ignore = false
    @State private var messageHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Host Message").font(.headline).accessibilityAddTraits(.isHeader)
                        Text(verbatim: prompt.server).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .layoutPriority(1)
                    ScrollView {
                        message
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                messageHeight = height
                            }
                    }
                    .frame(height: max(1, min(messageHeight, 320, geometry.size.height * 0.50)))
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle("Do not show this message again", isOn: $ignore)
                        HStack {
                            Spacer()
                            Button("OK") { confirm(ignore) }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                        }
                    }
                    .layoutPriority(2)
                }
                .padding(20)
                .frame(maxWidth: 420)
                .background(.background, in: RoundedRectangle(cornerRadius: 24))
                .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
                .padding(20)
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
                .accessibilityIdentifier("host-message-dialog")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var message: some View {
        Text(verbatim: prompt.message)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
}
#else
private struct HostMessageSheet: View {
    let prompt: HostMessagePrompt
    let confirm: (Bool) -> Void
    @State private var ignore = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Host Message").font(.headline)
            Text(verbatim: prompt.server).foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: prompt.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(idealHeight: 120, maxHeight: 250)
            Toggle("Do not show this message again", isOn: $ignore)
                .toggleStyle(.checkbox)
            HStack {
                Spacer()
                Button("OK") { confirm(ignore) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 360, idealWidth: 440)
        .interactiveDismissDisabled()
    }
}
#endif
