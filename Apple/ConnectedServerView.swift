import SwiftUI

struct ConnectedServerView: View {
    @ObservedObject var model: ServerModel
    @ObservedObject private var contacts = LocalContacts.shared
    var tabSelected = true
    #if os(macOS)
    var tabs: ServerTabs? = nil
    var connections: ServerConnectionsSection? = nil
    #else
    var mobileTabs: ServerTabs? = nil
    #endif
    @State private var selection: SidebarSelection?
    @State private var expansionServerKey: String?
    @State private var savedExpansion: Set<UInt64> = []
    @State private var revealedAncestors: Set<UInt64> = []
    @State private var confirmedChannel: UInt64?
    @State private var scrollRequest: ChannelScrollRequest?
    #if os(iOS)
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var widePhoneSplit = false
    @State private var channelViewport = MobileChannelViewport()
    @State private var chatOpenedFromCompactDetail = false
    #else
    @State private var compactColumn = NavigationSplitViewColumn.detail
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var chatFitsAlongside = false
    #endif
    @State private var showingChat = false
    @State private var chatSelection: ChatConversation?
    @State private var editorTarget: ChannelEditorTarget?
    @State private var channelPlacement: ChannelActionTarget?
    @State private var channelDeletion: ChannelActionTarget?
    @State private var channelDeletionError: String?
    @State private var fileTarget: ChannelFileTarget?
    @State private var playbackTarget: MemberSelection?
    @State private var pokeTarget: MemberPokeTarget?
    @State private var showingIdentity = false
    #if os(iOS)
    @State private var showingBookmarkManager = false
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
    @State private var directPermissionTarget: DirectPermissionEditorTarget?
    #endif
    @State private var awayTarget: AwayStatusTarget?
    @AppStorage(AwayPreferences.asksForReasonKey) private var asksForAwayReason = true
    @State private var updatingAway = false
    @State private var awayError: String?
    @State private var nicknameTarget: NicknameEditTarget?
    @State private var talkPowerRequestTarget: TalkPowerTarget?
    @State private var talkPowerChanging = false
    @State private var talkPowerError: TalkPowerFailure?
    @State private var prioritySpeakerError: TalkPowerFailure?
    @State private var verifiedPrioritySpeakerPermission: PrioritySpeakerPermissionKey?
    @State private var checkingPrioritySpeakerPermission = false
    @State private var verifiedGroupAssignment: GroupAssignmentAvailability?
    @State private var whisperTargets = WhisperTargetSelection()
    @State private var loadedWhisperAccount: ChatAccount?
    @State private var showingWhisperTargets = false
    @State private var showingWhisperHistory = false
    @State private var lockedRoom: Room?
    @State private var password = ""
    #if os(macOS)
    @State private var memberGroupAssignment: MemberGroupAssignmentTarget?
    @State private var memberPermissionTarget: MemberGroupAssignmentTarget?
    @State private var sidebarPrioritySpeakerMember: MemberSelection?
    @State private var memberDragTargets = MemberDragTargets()
    @State private var memberMoveInProgress = false
    @State private var memberMoveError: String?
    @State private var changingChannelGroup = false
    @State private var channelGroupError: String?
    @State private var ownChannelGroupChange: ChannelGroupChange?
    @State private var moderationTarget: MemberModerationTarget?
    @State private var banListTarget: ServerBanListTarget?
    @State private var moderationError: String?
    @State private var moderatingMember = false
    @State private var showRecovery = false
    @State private var showingPushToTalk = false
    @AppStorage(ChannelTreeDensity.storageKey) private var channelTreeDensity = ChannelTreeDensity.standard
    private static let toolbarButtonSize: CGFloat = 24
    #endif
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass

    private var usesCompactNavigation: Bool { usesPhoneColumnNavigation || widthClass == .compact }
    #endif

    private var usesPhoneColumnNavigation: Bool {
        #if os(iOS)
        Self.startsInChannelList && !widePhoneSplit
        #else
        false
        #endif
    }

    private static var startsInChannelList: Bool {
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

    private struct ChannelScrollRequest: Equatable {
        let serverKey: String?
        let channel: UInt64
        let nonce = UUID()
    }

    private struct ChannelFileTarget: Identifiable {
        let room: Room
        let session: Session
        let serverKey: String?
        let id = UUID()
    }

    #if os(macOS)
    private struct ChannelGroupChange {
        let target: MemberGroupAssignmentTarget
        let group: ListedGroup
    }
    #else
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
    // Keep enough room for the connection title, navigation item, and three trailing actions.
    @ScaledMetric(relativeTo: .headline) private var phoneToolbarMinimumWidth: CGFloat = 390

    private func mobileSidebar(tiled: Bool, availableWidth: CGFloat) -> some View {
        Group {
            if tiled {
                sidebar(tiled: true)
            } else {
                let chatVisible = showingChat && compactColumn == .sidebar
                VStack(spacing: 0) {
                    mobileSections(tiled: false)
                    ZStack {
                        sidebar()
                            .opacity(chatVisible ? 0 : 1)
                            .allowsHitTesting(!chatVisible)
                            .accessibilityHidden(chatVisible)
                        if chatVisible { mobileChat }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(mobileTabs == nil ? .automatic : .inline)
        .mobileServerConnectionToolbar(tabs: tabSelected && !tiled ? mobileTabs : nil,
                                       navigationTitle: model.server)
        .mobileAxisToolbar { vertical in
            if tabSelected && !tiled { mobileActions(vertical: vertical, availableWidth: availableWidth) }
        }
    }

    private func mobileDetail(tiled: Bool, availableWidth: CGFloat) -> some View {
        let chatVisible = showingChat && (tiled || compactColumn == .detail)
        let title = chatVisible && !tiled ? model.server : selectedDetailTitle
        return VStack(spacing: 0) {
            if tiled || chatVisible { mobileSections(tiled: tiled) }
            if chatVisible { mobileChat }
            else { channelDetail.frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .mobileServerConnectionToolbar(tabs: tabSelected && !tiled ? mobileTabs : nil,
                                       navigationTitle: title)
        .mobileAxisToolbar { vertical in
            if tabSelected {
                if tiled, let mobileTabs {
                    if #available(iOS 27.1, *), vertical {
                        ToolbarItem(placement: .topBarPinnedTrailing) { mobileDetailChannelActions }
                            .axisBehavior(.verticalPreferred)
                    } else {
                        ToolbarItem(placement: .topBarTrailing) { mobileDetailChannelActions }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        awayStatusButton(showsStatus: true).labelStyle(.iconOnly)
                        NewConnectionToolbarButton(tabs: mobileTabs)
                        Menu { moreActions(includesAwayStatus: false) } label: {
                            Label("More", systemImage: "ellipsis")
                        }
                    }
                } else {
                    mobileActions(vertical: vertical, availableWidth: availableWidth)
                }
            }
        }
    }

    private func mobileSections(tiled: Bool) -> some View {
        let count = model.unreadChatCount
        let page = Binding(get: { showingChat }, set: { chat in
            showingChat = chat
            chatOpenedFromCompactDetail = false
            if !tiled && !chat {
                selection = nil
                compactColumn = .sidebar
            }
        })
        return Picker("Server page", selection: page) {
            Text(tiled ? "Details" : "Channels").tag(false)
            (count > 0 ? Text("Chat (\(count))") : Text("Chat")).tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityIdentifier("server.sections")
    }

    private var mobileChat: some View {
        ChatView(model: model, selection: $chatSelection)
            .id(model.chatAccount)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    #else
    private func detailTitle(chatAlongside: Bool) -> String {
        if showingPushToTalk { return String(localized: "Push to Talk Panel") }
        return showingChat && !chatAlongside ? String(localized: "Text chat") : selectedDetailTitle
    }

    private var splitSidebar: some View {
        sidebar()
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 170, ideal: 245, max: 440)
    }

    private func splitDetail(alongside: Bool) -> some View {
        detailContent(chatAlongside: alongside)
            .onGeometryChange(for: Bool.self, of: { $0.size.width >= 740 }) { chatFitsAlongside = $0 }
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
            .sheet(item: $mobileGroupAssignment) { assignment in
                MemberGroupAssignmentView(model: model, target: assignment.target, kind: assignment.kind)
            }
            .onChange(of: isSelectedConnection) { _, selected in
                if !selected { mobileGroupAssignment = nil }
            }
        #endif
    }

    private var connectionContent: some View {
        #if os(macOS)
        memberMoveFeedback(channelActionDialogs(connectionDialogs(serverPermissionDialogs(memberGroupDialogs))))
        #else
        channelActionDialogs(connectionDialogs(observedConnection))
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
            let error = await model.changeChannel(.moveMember(clientId: member.clientID, databaseId: member.databaseID,
                                                              source: source, destination: destination),
                                                  generation: member.generation)
            memberMoveInProgress = false
            guard model.generation == member.generation,
                  tabs?.selected.model === model || tabs == nil else { return }
            memberMoveError = error
        }
    }
    #endif

    private func channelActionDialogs(_ content: some View) -> some View {
        content
            .sheet(item: $channelPlacement) { target in
                ChannelPlacementView(model: model, target: target)
            }
            .onChange(of: tabSelected) { _, selected in
                if !selected {
                    channelPlacement = nil
                    channelDeletion = nil
                    channelDeletionError = nil
                }
            }
            .alert("Delete channel?", isPresented: Binding {
                tabSelected && channelDeletion != nil
            } set: { visible in
                if !visible { channelDeletion = nil }
            }, presenting: channelDeletion) { target in
                Button("Cancel", role: .cancel) { }
                Button("Delete channel", role: .destructive) {
                    Task { await deleteChannel(target) }
                }
            } message: { target in
                Text(verbatim: target.room.name)
            }
            .alert("Couldn’t Delete Channel", isPresented: Binding {
                tabSelected && channelDeletionError != nil
            } set: { visible in
                if !visible, tabSelected { channelDeletionError = nil }
            }) {
                Button("OK") { channelDeletionError = nil }
            } message: {
                if let channelDeletionError {
                    Text(NSLocalizedString(channelDeletionError, comment: "Channel deletion error"))
                }
            }
    }

    private func deleteChannel(_ target: ChannelActionTarget) async {
        guard tabSelected, model.room(target.room.id) != nil else { return }
        let error = await model.changeChannel(.delete(channel: target.room.id), generation: target.generation)
        guard tabSelected, model.generation == target.generation else { return }
        channelDeletionError = error
    }

    private var connectionLayout: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 600
            #if os(iOS)
            let layout = MobileConnectionLayout(width: geometry.size.width, horizontal: widthClass, vertical: heightClass)
            #endif
            VStack(spacing: 0) {
                if tabSelected, let poke = model.pendingPokes.first {
                    ClientPokeBanner(poke: poke, dismiss: model.dismissPoke)
                    Divider()
                }
                #if os(iOS)
                serverSplit(layout: layout)
                #else
                serverSplit(alongside: chatFitsAlongside)
                #endif
                Divider()
                VoiceControls(model: model, audio: model.audio, compact: narrow, revealChannel: revealCurrent,
                              whisperControl: whisperControl)
            }
        }
    }

    #if os(iOS)
    private func serverSplit(layout: MobileConnectionLayout) -> some View {
        MobileConnectionSplit(layout: layout, compactColumn: $compactColumn) {
            mobileSidebar(tiled: layout.isTiled, availableWidth: layout.width)
        } detail: {
            mobileDetail(tiled: layout.isTiled, availableWidth: layout.width)
        }
        .onChange(of: compactColumn) { _, column in
            if !layout.isTiled && column == .sidebar && chatOpenedFromCompactDetail {
                showingChat = false
                chatOpenedFromCompactDetail = false
            }
        }
        .onChange(of: layout.isTiled, initial: true) { _, tiled in
            if tiled {
                chatOpenedFromCompactDetail = false
                if !showingChat, selection == nil, let current = model.currentChannel {
                    selection = .channel(current)
                }
            } else if showingChat && !chatOpenedFromCompactDetail {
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
        .onChange(of: detailTitle(chatAlongside: alongside), initial: true) { _, title in
            model.updateWindowTitle(title)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    #endif

    private var connectionLifecycle: some View {
        connectionLayout
        .onChange(of: model.chatAccount) { chatSelection = nil }
        #if os(iOS)
        .onChange(of: model.pendingChatNavigation, initial: true) { _, target in
            guard let target else { return }
            model.pendingChatNavigation = nil
            showChat(target)
        }
        #endif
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
                showingChat = false
                #if os(macOS)
                showingPushToTalk = false
                #endif
                compactColumn = .detail
            }
        }
        .onChange(of: selection != nil && selectedRoom == nil && selectedMember == nil && !model.reconnecting) { _, missing in
            if missing, let current = model.currentChannel { locate(current) }
        }
        .onChange(of: canEditSelf) { _, available in
            if !available {
                awayTarget = nil
                awayError = nil
                nicknameTarget = nil
                talkPowerRequestTarget = nil
            }
        }
        .onChange(of: model.generation) { _, generation in
            if let awayTarget, awayTarget.generation != generation { self.awayTarget = nil }
            if let nicknameTarget, nicknameTarget.generation != generation { self.nicknameTarget = nil }
            if let talkPowerRequestTarget, talkPowerRequestTarget.generation != generation { self.talkPowerRequestTarget = nil }
            if let pokeTarget, pokeTarget.member.generation != generation { self.pokeTarget = nil }
        }
        .onChange(of: model.connectedSession.map(ObjectIdentifier.init)) { _, session in
            if let awayTarget, ObjectIdentifier(awayTarget.session) != session { self.awayTarget = nil }
            if let nicknameTarget, ObjectIdentifier(nicknameTarget.session) != session { self.nicknameTarget = nil }
            if let talkPowerRequestTarget, ObjectIdentifier(talkPowerRequestTarget.session) != session { self.talkPowerRequestTarget = nil }
            if let pokeTarget, ObjectIdentifier(pokeTarget.session) != session { self.pokeTarget = nil }
        }
    }

    private var connectionSelfActions: some View {
        connectionLifecycle
        .sheet(item: $awayTarget) { target in
            AwayReasonForm(reason: UserDefaults.standard.string(forKey: target.reasonKey) ?? "") { reason, skipsPrompt in
                guard isCurrentAwayTarget(target) else { return }
                awayTarget = nil
                updateAwayStatus(reason, target: target, disablesPrompt: skipsPrompt)
            }
        }
        .alert("Away Status", isPresented: Binding {
            awayError != nil
        } set: { visible in
            if !visible { awayError = nil }
        }) {
            Button("OK") { awayError = nil }
        } message: {
            Text(awayError ?? "")
        }
        .sheet(item: $nicknameTarget) { target in
            NicknameEditView(target: target) { name in
                guard nicknameTarget?.id == target.id, isSelectedConnection else { return "Connection interrupted" }
                return await model.changeNickname(name, session: target.session, generation: target.generation)
            }
        }
        .onChange(of: model.currentChannel) { _, channel in
            if let talkPowerRequestTarget, talkPowerRequestTarget.channel != channel {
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
        .sheet(isPresented: $showingWhisperTargets) {
            if let account = whisperAccount, loadedWhisperAccount == account {
                WhisperTargetsView(selection: Binding(
                    get: { whisperTargets },
                    set: { updated in
                        guard whisperAccount == account, loadedWhisperAccount == account else { return }
                        whisperTargets = updated
                        updated.save(for: account)
                    }
                ), visible: VisibleWhisperTargets(model.channels))
            }
        }
        .sheet(isPresented: $showingWhisperHistory) {
            if let account = model.chatAccount {
                WhisperHistoryView(account: account)
            }
        }
        .onChange(of: isSelectedConnection) { _, selected in
            if selected {
                loadWhisperTargets(for: whisperAccount)
            } else {
                showingWhisperTargets = false
                showingWhisperHistory = false
            }
        }
        .onChange(of: whisperAccount, initial: true) { _, account in loadWhisperTargets(for: account) }
        .onChange(of: model.chatAccount) { _, _ in showingWhisperHistory = false }
        .onChange(of: model.connectedSession.map(ObjectIdentifier.init)) { _, _ in
            showingWhisperTargets = false
            prioritySpeakerError = nil
        }
        .sheet(item: $editorTarget) { target in
            ChannelManagementView(model: model, target: target)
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
        .onChange(of: model.channelTreeServerKey) { _, key in
            if let target = fileTarget, let key, target.serverKey != key { fileTarget = nil }
        }
        .sheet(item: $fileTarget) { target in
            ChannelFilesView(session: target.session, room: target.room, online: !model.reconnecting) {
                isCurrentFileTarget(target)
            }
        }
    }

    #if os(macOS)
    private var memberGroupDialogs: some View {
        observedConnection
        .sheet(item: $banListTarget) { target in
            ServerBanListView(target: target)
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
            Text(verbatim: error)
        }
        .sheet(item: $memberGroupAssignment) { target in
            MemberGroupAssignmentView(model: model, target: target)
        }
        .sheet(item: $memberPermissionTarget) { target in
            MemberPermissionsView(model: model, target: target)
        }
        .onChange(of: tabSelected) { _, selected in
            if !selected {
                memberGroupAssignment = nil
                memberPermissionTarget = nil
                ownChannelGroupChange = nil
                channelGroupError = nil
                moderationTarget = nil
                moderationError = nil
                banListTarget = nil
            }
        }
        .alert("Change Your Groups?", isPresented: Binding(get: { tabSelected && ownChannelGroupChange != nil }, set: { visible in
            if !visible { ownChannelGroupChange = nil }
        }), presenting: ownChannelGroupChange) { change in
            Button("Cancel", role: .cancel) { }
            Button("Change Group") {
                ownChannelGroupChange = nil
                Task { await setChannelGroup(change, confirmed: true) }
            }
        } message: { change in
            Text("Switch your channel group to \(change.group.name)? This may change your permissions in this channel.")
        }
        .alert("Couldn’t Change Group", isPresented: Binding(get: { tabSelected && channelGroupError != nil }, set: { visible in
            if !visible { channelGroupError = nil }
        }), presenting: channelGroupError) { _ in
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
                MemberPlaybackSettings(member: member, voice: voice)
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
                memberPermissionTarget = nil
                ownChannelGroupChange = nil
                channelGroupError = nil
                moderationTarget = nil
                moderationError = nil
                banListTarget = nil
                #endif
                playbackTarget = nil
            }
        }
        .sheet(isPresented: $showingContacts) { LocalContactsView() }
        .sheet(isPresented: $showingIdentity) {
            VStack(alignment: .leading, spacing: 12) {
                Text("TeamSpeak Identity UID").font(.headline)
                Text(model.identityUID).font(.body.monospaced()).textSelection(.enabled)
                Button("Done") { showingIdentity = false }
            }.padding().presentationDetents([.medium])
        }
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
            TemporaryPasswordsView(target: target, channels: model.channels) {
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
            PrivilegeKeyManagementView(target: target, channels: model.channels) {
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
                directPermissionTarget = nil
                #endif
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
            directPermissionTarget = nil
            #endif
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
            directPermissionTarget = nil
            #endif
            if let offlineMessagesTarget, offlineMessagesTarget.generation != generation {
                self.offlineMessagesTarget = nil
            }
        }
        .alert("Channel Password", isPresented: Binding(get: { lockedRoom != nil }, set: { if !$0 { lockedRoom = nil } }), presenting: lockedRoom) { room in
            SecureField("Password", text: $password)
            Button("Join") { join(room, password: password); password = "" }
            Button("Cancel", role: .cancel) { password = "" }
        } message: { Text($0.name) }
        .alert("Couldn’t Change Channel Subscription", isPresented: Binding {
            tabSelected && model.subscriptionError != nil
        } set: { visible in
            if !visible { model.subscriptionError = nil }
        }) {
            Button("OK") { model.subscriptionError = nil }
        } message: { Text(model.subscriptionError ?? "") }
        .alert("Couldn’t Join Channel", isPresented: showingJoinError) {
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
            .sheet(item: $directPermissionTarget) { target in
                DirectPermissionsView(target: target) {
                    isSelectedConnection && model.connectedSession === target.session
                        && model.generation == target.generation
                }
            }
    }
    #endif

    #if os(macOS)
    @ViewBuilder private func detailContent(chatAlongside: Bool) -> some View {
        if let tabs, showingPushToTalk {
            PushToTalkPanel(tabs: tabs)
        } else {
            channelAndChat(alongside: chatAlongside)
        }
    }

    private func channelAndChat(alongside: Bool) -> some View {
        HStack(spacing: 0) {
            if !showingChat || alongside {
                channelDetail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showingChat {
                if alongside { Divider() }
                ChatView(model: model, selection: $chatSelection)
                    .id(model.chatAccount)
                    .frame(maxWidth: alongside ? 370 : .infinity, maxHeight: .infinity)
            }
        }
    }

    #endif

    private func sidebar(tiled: Bool = false) -> some View {
        ScrollViewReader { proxy in
            List(selection: sidebarSelection(tiled: tiled)) {
                #if os(macOS)
                if let connections { connections }
                Section {
                    if model.reconnecting {
                        Label("Reconnecting…", systemImage: "arrow.clockwise")
                            .foregroundStyle(.secondary)
                    } else if showRecovery {
                        Label("Reconnected", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    channelRows
                } header: {
                    HStack {
                        Text("Channels")
                        Spacer()
                        channelTreeMenu
                    }
                }
                #else
                if tiled, let mobileTabs, mobileTabs.showsConnectionSwitcher {
                    MobileServerConnectionsSection(tabs: mobileTabs)
                }
                Section {
                    channelRows
                } header: {
                    if tiled {
                        HStack {
                            if model.reconnecting {
                                Label("Reconnecting…", systemImage: "arrow.clockwise")
                            } else {
                                Text("Channels")
                            }

                        }
                    } else if model.reconnecting {
                        Label("Reconnecting…", systemImage: "arrow.clockwise")
                    }
                }
                #endif
            }
            #if os(macOS)
            .environment(\.sidebarRowSize, channelTreeDensity == .compact ? .small : .medium)
            .environment(\.sidebarMemberHover, onSidebarMemberHover)
            #else
            .environment(\.mobileChannelViewport, channelViewport)
            #endif
            .contextMenu(forSelectionType: SidebarSelection.self, menu: sidebarContextMenu, primaryAction: sidebarPrimaryAction)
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
                let anchor = channelViewport.anchor
                #endif
                await Task.yield()
                guard !Task.isCancelled, !model.reconnecting else { return }
                if let request = scrollRequest, request.serverKey == model.channelTreeServerKey,
                   let path = ChannelNode.path(to: request.channel, in: model.channels),
                   path.dropLast().allSatisfy(expanded.contains) {
                    #if os(iOS)
                    if channelViewport.lastReveal != request.nonce {
                        channelViewport.lastReveal = request.nonce
                        proxy.scrollTo(request.channel, anchor: .center)
                        return
                    }
                    #else
                    proxy.scrollTo(request.channel, anchor: .center)
                    #endif
                }
                #if os(iOS)
                if let anchor, let path = ChannelNode.path(to: anchor, in: model.channels),
                   path.dropLast().allSatisfy(expanded.contains) {
                    proxy.scrollTo(anchor, anchor: .top)
                }
                #endif
            }
        }
    }

    private func sidebarSelection(tiled: Bool) -> Binding<SidebarSelection?> {
        #if os(iOS)
        let presentsChatInList = !tiled && showingChat && !chatOpenedFromCompactDetail
        return Binding(get: { presentsChatInList ? nil : selection }, set: { target in
            guard !presentsChatInList, selection != target else { return }
            selection = target
            if tiled && target != nil { showingChat = false }
        })
        #else
        $selection
        #endif
    }

    private var channelRows: some View {
        ChannelRows(nodes: model.channels, current: model.currentChannel, expanded: channelExpansion,
                    audio: model.audio, generation: model.generation, selection: $selection, memberDragScope: memberDragScope) { room in
            #if os(iOS)
            mobileChannelRowMenu(room)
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
            guard items.count == 1, case .channel(let id)? = items.first, let room = model.room(id) else { return }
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
        if items.isEmpty { channelTreeActions }
        #endif
        if items.count == 1, let item = items.first {
            switch item {
            case .channel(let id):
                #if os(macOS)
                if let room = model.room(id) { channelRowActions(room) }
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
                    }
                }
                #endif
            }
        }
    }

    #if os(iOS)
    @ViewBuilder private func mobileChannelRowMenu(_ room: Room) -> some View {
        Button("Details", systemImage: "info.circle") { openSidebarDetails(.channel(room.id)) }
        if room.id == model.currentChannel {
            if !model.reconnecting, let invite = ServerInvite.shareURL(address: model.address, channelID: room.id) {
                let generation = model.generation
                Button("Copy channel invite link", systemImage: "link") {
                    guard isSelectedConnection, model.currentChannel == room.id,
                          liveChannel(room.id, generation: generation) != nil else { return }
                    ServerInviteCopyButton.copy(invite)
                }
            }
        } else {
            channelJoinAction(room)
        }
    }
    #endif

    private func openSidebarDetails(_ target: SidebarSelection) {
        guard isSelectedConnection else { return }
        switch target {
        case .channel(let id):
            guard model.room(id) != nil else { return }
        case .member(let member):
            guard findMember(member) != nil else { return }
        }
        #if os(iOS)
        showingChat = false
        #endif
        selection = target
        compactColumn = .detail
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
            Button("Playback settings", systemImage: "slider.horizontal.3") {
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

    #if os(iOS)
    @ViewBuilder private func mobileMemberActions(for member: RoomMember, in room: Room, target: MemberSelection,
                                                   avatarControls: AvatarControls?) -> some View {
        if isSelectedConnection {
            if member.isSelf {
                Section("Profile") {
                    avatarControls
                    Button("Change Nickname", systemImage: "pencil", action: editNickname).disabled(!canEditSelf)
                    awayStatusButton()
                }
            } else {
                if member.uid != nil {
                    Section("Communication") {
                        privateMessageButton(target)
                        memberPokeAction(member, target: target)
                        memberOfflineMessageAction(member, target: target)
                    }
                }
                contactActions(for: member, target: target)
            }
            if canAdjustMemberPlayback(member) || canChangeMemberTalkPower(member, in: room)
                || canModifyPrioritySpeaker(member, in: room) || (member.isSelf && canRequestSelfTalkPower) {
                Section("Audio") {
                    memberPlaybackAction(member, target: target)
                    if member.isSelf { selfTalkPowerAction }
                    memberTalkPowerAction(member, in: room)
                    prioritySpeakerAction(member, in: room)
                }
            }
            if member.databaseId != 0, let session = model.groupPermissionSession {
                let assignment = MemberGroupAssignmentTarget(member: target, session: session, channel: room.id)
                let eligible = groupAssignmentAvailability(for: member, in: room)
                if !member.isSelf || eligible != nil {
                    Section("Moderation") {
                        if eligible?.server.isEmpty == false {
                            Button("Set Server Group", systemImage: "person.2.badge.gearshape") {
                                openMobileGroupAssignment(assignment, kind: .server)
                            }
                        }
                        if eligible?.channel.isEmpty == false {
                            Button("Set Channel Group", systemImage: "person.wave.2") {
                                openMobileGroupAssignment(assignment, kind: .channel)
                            }
                        }
                        memberReportAction(member, target: target)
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
        if inContextMenu, !member.isSelf, member.uid != nil { privateMessageButton(target) }
        memberPokeAction(member, target: target)
        memberOfflineMessageAction(member, target: target)
        memberPlaybackAction(member, target: target)
        contactActions(for: member, target: target)
        memberTalkPowerAction(member, in: room)
        if inContextMenu { prioritySpeakerAction(member, in: room) }
        memberReportAction(member, target: target)
        if !member.isSelf, member.databaseId != 0, let session = model.groupPermissionSession {
            let target = MemberGroupAssignmentTarget(member: target, session: session, channel: room.id)
            Divider()
            moderationButton(.kickChannel, target: target, name: member.name)
            moderationButton(.kickServer, target: target, name: member.name)
            moderationButton(.banOneHour, target: target, name: member.name)
            banListButton
        }
        if member.databaseId != 0, let session = model.groupPermissionSession {
            let assignment = MemberGroupAssignmentTarget(member: target, session: session, channel: room.id)
            if let eligible = groupAssignmentAvailability(for: member, in: room) {
                if !eligible.server.isEmpty {
                    Button("Set Server Group", systemImage: "person.2.badge.gearshape") {
                        guard isSelectedConnection, assignment.liveMember(in: model) != nil,
                              groupAssignmentAvailability(for: member, in: room)?.server.isEmpty == false else { return }
                        memberGroupAssignment = assignment
                    }
                }
                if !eligible.channel.isEmpty {
                    channelGroupMenu(for: member, target: assignment, eligible: eligible.channel)
                }
            }
            Button("Effective permissions", systemImage: "checklist") {
                guard tabSelected, assignment.liveMember(in: model) != nil else { return }
                memberPermissionTarget = assignment
            }
            Menu("Edit Permissions", systemImage: "pencil") {
                Button("Member Permissions") {
                    guard tabSelected, assignment.liveMember(in: model) != nil else { return }
                    directPermissionTarget = .init(session: session, generation: target.generation,
                                                   subject: .client(databaseId: member.databaseId), name: member.name)
                }
                Button("Channel Member Permissions") {
                    guard tabSelected, assignment.liveMember(in: model) != nil else { return }
                    directPermissionTarget = .init(
                        session: session, generation: target.generation,
                        subject: .channelClient(channelId: room.id, databaseId: member.databaseId),
                        name: "\(member.name) · \(room.name)"
                    )
                }
            }
        }
    }

    private func moderationButton(_ operation: MemberModeration, target: MemberGroupAssignmentTarget, name: String) -> some View {
        let action = MemberModerationTarget(operation: operation, target: target, name: name)
        return Button(action.title, role: .destructive) {
            guard tabSelected else { return }
            moderationTarget = action
        }
        .disabled(moderatingMember || model.reconnecting)
    }

    private var banListButton: some View {
        Button("Manage Server Bans", systemImage: "hand.raised") {
            guard tabSelected, let session = model.groupPermissionSession else { return }
            banListTarget = ServerBanListTarget(session: session, generation: model.groupPermissionGeneration)
        }
        .disabled(model.reconnecting)
    }

    @MainActor private func moderateMember(_ action: MemberModerationTarget) async {
        let target = action.target
        let member = target.member
        guard tabSelected, !moderatingMember else { return }
        guard model.groupPermissionSession === target.session, model.groupPermissionGeneration == member.generation else {
            moderationError = String(localized: "Connection interrupted")
            return
        }
        moderatingMember = true
        defer { moderatingMember = false }
        let error = await target.session.moderateMember(operation: action.operation, clientId: member.clientID,
                                                         databaseId: member.databaseID, channel: target.channel,
                                                         generation: member.generation)
        guard tabSelected, model.groupPermissionSession === target.session else { return }
        moderationError = error
    }

    private func channelGroupMenu(for member: RoomMember, target: MemberGroupAssignmentTarget,
                                  eligible: Set<UInt64>) -> some View {
        Menu("Set Channel Group", systemImage: "person.wave.2") {
            let groups = model.channelGroups.filter { eligible.contains($0.id) }
            if let current = member.channelGroup, !groups.contains(where: { $0.id == current.id }) {
                channelGroupItem(current, selected: true, target: target)
            } else if groups.isEmpty {
                Text("No assignable groups.")
            }
            ForEach(groups, id: \.id) { group in
                channelGroupItem(group, selected: member.channelGroup?.id == group.id, target: target)
            }
        }
        .disabled(changingChannelGroup)
    }

    private func channelGroupItem(_ group: ListedGroup, selected: Bool, target: MemberGroupAssignmentTarget) -> some View {
        Toggle(isOn: Binding(get: { selected }, set: { chosen in
            guard chosen else { return }
            Task { await setChannelGroup(ChannelGroupChange(target: target, group: group)) }
        })) {
            Text(verbatim: group.name)
        }
        .disabled(selected)
    }

    @MainActor private func setChannelGroup(_ change: ChannelGroupChange, confirmed: Bool = false) async {
        let target = change.target
        guard tabSelected, !changingChannelGroup, ownChannelGroupChange == nil,
              model.channelGroups.contains(where: { $0.id == change.group.id }),
              let member = target.liveMember(in: model), member.channelGroup?.id != change.group.id else { return }
        if member.isSelf, !confirmed {
            ownChannelGroupChange = change
            return
        }
        changingChannelGroup = true
        defer { changingChannelGroup = false }
        let selection = target.member
        let options = await target.session.memberGroupAssignmentOptions(kind: .channel, clientId: selection.clientID,
                                                                         databaseId: selection.databaseID, channel: target.channel,
                                                                         generation: selection.generation)
        guard isSelectedConnection, target.liveMember(in: model) != nil else { return }
        guard options.contains(where: { $0.id == change.group.id }) else {
            channelGroupError = String(localized: "Permission denied")
            return
        }
        let response = await target.session.setMemberChannelGroup(group: change.group.id, clientId: selection.clientID,
                                                                   databaseId: selection.databaseID, channel: target.channel,
                                                                   generation: selection.generation)
        guard model.groupPermissionSession === target.session, model.groupPermissionGeneration == selection.generation else { return }
        channelGroupError = response.error
    }
    #endif

    #if os(macOS)
    private var channelTreeMenu: some View {
        Menu {
            channelTreeActions
        } label: {
            Label("Channel list actions", systemImage: "list.bullet")
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Channel list actions")
    }
    #endif

    private var channelTreeActions: some View {
        let generation = model.generation
        return Group {
            Button("Create channel", systemImage: "plus") {
                guard !model.reconnecting, model.generation == generation else { return }
                editorTarget = ChannelEditorTarget(parent: 0, room: nil, generation: generation)
            }
            .disabled(model.reconnecting)
            #if os(macOS)
            banListButton
            #endif
            channelExpansionActions
        }
    }

    @ViewBuilder private func channelSubscriptionMenu(_ room: Room) -> some View {
        if room.id != model.currentChannel || model.hasSubchannels(room.id) {
            #if os(macOS)
            Menu("Channel Subscriptions", systemImage: "eye") { channelSubscriptionActions(room) }
                .disabled(model.reconnecting || model.changingSubscription)
            #else
            Section("Channel Subscriptions") { channelSubscriptionActions(room) }
            #endif
        }
    }

    @ViewBuilder private func channelSubscriptionActions(_ room: Room) -> some View {
        let generation = model.generation
        if room.id != model.currentChannel {
            let title: LocalizedStringKey = room.subscribed ? "Unsubscribe" : "Subscribe"
            Button(title, systemImage: room.subscribed ? "eye.slash" : "eye") {
                model.changeChannelSubscription(room.id, subtree: false, subscribed: !room.subscribed, generation: generation)
            }
            .disabled(model.reconnecting || model.changingSubscription)
        }
        if model.hasSubchannels(room.id) {
            Button("Subscribe to Channel and Subchannels", systemImage: "eye") {
                model.changeChannelSubscription(room.id, subtree: true, subscribed: true, generation: generation)
            }
            .disabled(model.reconnecting || model.changingSubscription)
            Button("Unsubscribe from Channel and Subchannels", systemImage: "eye.slash") {
                model.changeChannelSubscription(room.id, subtree: true, subscribed: false, generation: generation)
            }
            .disabled(model.reconnecting || model.changingSubscription)
        }
    }

    private func liveChannel(_ id: UInt64, generation: UInt64) -> Room? {
        guard !model.reconnecting, model.generation == generation else { return nil }
        return model.room(id)
    }

    @ViewBuilder private func channelJoinAction(_ room: Room) -> some View {
        if room.id != model.currentChannel {
            let generation = model.generation
            Button("Join Channel", systemImage: "arrow.right.circle") {
                if let current = liveChannel(room.id, generation: generation) { requestJoin(current) }
            }
            .disabled(model.joining || model.reconnecting)
        }
    }

    private func channelFilesAction(_ room: Room) -> some View {
        let generation = model.generation
        return Button("Open channel files", systemImage: "folder") {
            if let current = liveChannel(room.id, generation: generation) { openChannelFiles(current) }
        }
        .disabled(model.reconnecting || model.fileSession == nil)
    }

    @ViewBuilder private func channelManagementActions(_ room: Room, includesDeletion: Bool = true) -> some View {
        let generation = model.generation
        Button("Edit channel", systemImage: "pencil") {
            guard let current = liveChannel(room.id, generation: generation) else { return }
            editorTarget = ChannelEditorTarget(parent: current.parent, room: current, generation: generation)
        }
        .disabled(model.reconnecting)
        Button("Create subchannel", systemImage: "plus.rectangle.on.folder") {
            guard let current = liveChannel(room.id, generation: generation) else { return }
            editorTarget = ChannelEditorTarget(parent: current.id, room: nil, generation: generation)
        }
        .disabled(model.reconnecting)
        Button("Move channel", systemImage: "folder.badge.arrow.forward") {
            guard let current = liveChannel(room.id, generation: generation) else { return }
            channelPlacement = ChannelActionTarget(room: current, generation: generation)
        }
        .disabled(model.reconnecting)
        if includesDeletion { channelDeleteAction(room) }
    }

    private func channelDeleteAction(_ room: Room) -> some View {
        let generation = model.generation
        return Button("Delete channel", systemImage: "trash", role: .destructive) {
            guard let current = liveChannel(room.id, generation: generation) else { return }
            channelDeletion = ChannelActionTarget(room: current, generation: generation)
        }
        .disabled(model.reconnecting)
    }

    #if os(macOS)
    @ViewBuilder private func channelRowActions(_ room: Room) -> some View {
        let generation = model.generation
        channelJoinAction(room)
        channelSubscriptionMenu(room)
        channelManagementActions(room, includesDeletion: false)
        if !model.reconnecting { ServerInviteCopyButton(address: model.address, channelID: room.id) }
        channelFilesAction(room)
        Button("Channel Permissions", systemImage: "checklist") {
            guard isSelectedConnection, let current = liveChannel(room.id, generation: generation),
                  let session = model.connectedSession else { return }
            directPermissionTarget = .init(session: session, generation: generation,
                                           subject: .channel(channelId: current.id), name: current.name)
        }
        .disabled(model.reconnecting || model.connectedSession == nil)
        channelDeleteAction(room)
    }
    #endif

    #if os(iOS)
    private var inviteChannel: Room? {
        if case .channel(let id)? = selection, let room = model.room(id) { return room }
        return model.currentRoom
    }

    private var phoneActionsPlacement: ToolbarItemPlacement {
        if #available(iOS 27.0, *) { .topBarPinnedTrailing }
        else { .topBarTrailing }
    }

    @ToolbarContentBuilder private func mobileActions(vertical: Bool, availableWidth: CGFloat) -> some ToolbarContent {
        if !vertical && UIDevice.current.userInterfaceIdiom == .phone {
            let showsChannelActions = availableWidth >= phoneToolbarMinimumWidth
            ToolbarItem(placement: phoneActionsPlacement) {
                HStack(spacing: 0) {
                    if showsChannelActions {
                        Menu { channelTreeActions } label: {
                            Image(systemName: "list.bullet").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Channel actions")
                        .accessibilityIdentifier("mobile-detail-channel-actions")
                    }
                    let away = selfMember?.awayMessage != nil
                    Button(action: toggleAwayStatus) {
                        Image(systemName: away ? "moon.fill" : "moon").frame(width: 44, height: 44)
                    }
                    .disabled(!canEditSelf || updatingAway)
                    .accessibilityLabel(away ? Text("Clear Away Status") : Text("Away Status"))
                    .accessibilityAddTraits(away ? .isSelected : [])
                    Menu {
                        moreActions(includesAwayStatus: false, includesChannelActions: !showsChannelActions)
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("More")
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
        } else if #available(iOS 27.0, *) {
            ToolbarItem(placement: vertical ? .primaryAction : .topBarPinnedTrailing) {
                awayStatusButton(showsStatus: true).labelStyle(.iconOnly)
            }
            if #available(iOS 27.1, *), vertical {
                ToolbarItem(placement: .topBarPinnedTrailing) { mobileDetailChannelActions }
                    .axisBehavior(.verticalPreferred)
            } else {
                ToolbarItem(placement: .topBarTrailing) { mobileDetailChannelActions }
            }
            ToolbarOverflowMenu { moreActions(includesAwayStatus: false) }
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
                awayStatusButton(showsStatus: true).labelStyle(.iconOnly)
                mobileDetailChannelActions
                Menu {
                    moreActions(includesAwayStatus: false)
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
    }
    #else
    private var regularActions: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            HStack(spacing: 0) {
                panelToggle("Text chat", systemImage: model.unreadChat ? "text.bubble.fill" : "text.bubble",
                            isShowing: $showingChat, otherPanel: $showingPushToTalk)
                    .accessibilityValue(Text("\(model.unreadChatCount) unread messages"))
                if tabs != nil {
                    panelToggle("Push to Talk Panel", systemImage: "waveform", isShowing: $showingPushToTalk, otherPanel: $showingChat)
                }
            }
            .labelStyle(.iconOnly)
            if let tabs { NewConnectionToolbarButton(tabs: tabs) }
        }
    }
    #endif

    #if os(iOS)
    private var mobileDetailChannelActions: some View {
        mobileChannelActionsMenu
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("mobile-detail-channel-actions")
    }

    private var mobileChannelActionsMenu: some View {
        Menu("Channel actions", systemImage: "list.bullet") { channelTreeActions }
    }
    #endif

    private func awayStatusButton(showsStatus: Bool = false) -> some View {
        let away = selfMember?.awayMessage != nil
        return Button(away ? "Clear Away Status" : "Away Status",
                      systemImage: showsStatus && !away ? "moon" : "moon.fill", action: toggleAwayStatus)
            .disabled(!canEditSelf || updatingAway)
            .accessibilityAddTraits(showsStatus && away ? .isSelected : [])
    }

    private func saveCurrentBookmark() {
        guard isSelectedConnection, !model.address.isEmpty else { return }
        let bookmark = ServerBookmark(name: model.server, address: model.address, nickname: model.nickname,
                                      identity: .init(uid: model.selectedIdentityUID))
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

    private func showOfflineMessages() {
        guard isSelectedConnection, let session = model.connectedSession else { return }
        offlineMessagesTarget = .init(session: session, generation: model.generation, account: model.chatAccount)
    }

    #if os(iOS)
    @ViewBuilder private func moreActions(includesAwayStatus: Bool = true,
                                          includesChannelActions: Bool = false) -> some View {
        Button("Show current channel", systemImage: "person.wave.2", action: revealCurrent)
        if includesChannelActions { mobileChannelActionsMenu }
        Section {
            if let mobileTabs {
                Menu("Bookmarks", systemImage: "bookmark") {
                    BookmarkConnectionMenuItems(connect: mobileTabs.connect(to:))
                }
            }
            Button("Manage bookmarks", systemImage: "bookmark") { showingBookmarkManager = true }
            Button("Save current connection as bookmark", systemImage: "bookmark.fill", action: saveCurrentBookmark)
        }
        Section {
            Button("Change Nickname", systemImage: "pencil", action: editNickname)
                .disabled(!canEditSelf)
            if includesAwayStatus { awayStatusButton() }
            Button("My Identity", systemImage: "person.text.rectangle") { showingIdentity = true }
            selfTalkPowerAction
            Button("Whisper Targets", systemImage: "ear") { showingWhisperTargets = true }
                .disabled(!isSelectedConnection || whisperAccount == nil)
            Button("Whisper History", systemImage: "clock") { showingWhisperHistory = true }
                .disabled(!isSelectedConnection || model.chatAccount == nil)
            Button("Local contacts", systemImage: "person.2") { showingContacts = true }
            Button("Offline Messages", systemImage: "envelope", action: showOfflineMessages)
                .disabled(model.connectedSession == nil)
        }
        Section {
            if model.connectedSession != nil {
                Button("Use Privilege Key", systemImage: "key", action: showUsePrivilegeKey)
                Button("Temporary Server Passwords", systemImage: "clock", action: showTemporaryPasswords)
                ServerInviteCopyButton(address: model.address)
                if let room = inviteChannel {
                    ServerInviteCopyButton(address: model.address, channelID: room.id)
                }
            }
            Button("Disconnect", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                if let mobileTabs { mobileTabs.disconnect(model) } else { model.disconnect() }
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
            isAway: selfMember?.awayMessage != nil,
            hasTalkPowerRequest: selfMember?.talkPowerRequest != nil,
            run: performMacMenuAction
        )
    }

    private func canPerformMacMenuAction(_ action: MacConnectionMenu.Action) -> Bool {
        guard isSelectedConnection else { return false }
        switch action {
        case .showCurrentChannel: return model.currentChannel != nil
        case .toggleAway: return canEditSelf && !updatingAway
        case .changeNickname: return canEditSelf
        case .talkPower: return canRequestSelfTalkPower && !talkPowerChanging && !model.joining
        case .whisperTargets: return whisperAccount != nil
        case .whisperHistory: return model.chatAccount != nil
        case .localContacts, .myIdentity, .toggleChat, .toggleSidebar: return true
        case .togglePushToTalkPanel: return tabs != nil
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
        case .showCurrentChannel: revealCurrent()
        case .toggleAway: toggleAwayStatus()
        case .changeNickname: editNickname()
        case .talkPower: toggleSelfTalkPowerRequest()
        case .whisperTargets: showingWhisperTargets = true
        case .whisperHistory: showingWhisperHistory = true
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
            if let url = ServerInvite.shareURL(address: model.address) { ServerInviteCopyButton.copy(url) }
        case .offlineMessages: showOfflineMessages()
        case .toggleChat: setPanel(!showingChat, isShowing: $showingChat, otherPanel: $showingPushToTalk)
        case .togglePushToTalkPanel:
            setPanel(!showingPushToTalk, isShowing: $showingPushToTalk, otherPanel: $showingChat)
        case .toggleSidebar: toggleSidebarVisibility()
        }
    }

    private func setPanel(_ value: Bool, isShowing: Binding<Bool>, otherPanel: Binding<Bool>) {
        otherPanel.wrappedValue = false
        isShowing.wrappedValue = value
        compactColumn = .detail
    }
    #endif

    #if os(macOS)
    private func panelToggle(_ title: LocalizedStringKey, systemImage: String, isShowing: Binding<Bool>,
                             otherPanel: Binding<Bool>) -> some View {
        Toggle(isOn: Binding(get: { isShowing.wrappedValue }, set: { visible in
            setPanel(visible, isShowing: isShowing, otherPanel: otherPanel)
        })) {
            Label(title, systemImage: systemImage)
                .frame(width: Self.toolbarButtonSize, height: Self.toolbarButtonSize)
        }
        .toggleStyle(.button)
        .help(Text(title))
        .accessibilityAddTraits(isShowing.wrappedValue ? .isSelected : [])
    }
    #endif

    @ViewBuilder private var channelDetail: some View {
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
            ServerMemberDetails(member: result.member, channel: result.room.name, inheritedGroupSource: inheritedSource,
                                avatarControls: avatarControls) {
                #if os(iOS)
                mobileMemberActions(for: result.member, in: result.room, target: target, avatarControls: avatarControls)
                #else
                if isSelectedConnection && !result.member.isSelf {
                    if result.member.uid != nil { privateMessageButton(target) }
                    Menu {
                        memberActions(for: result.member, in: result.room, target: target, inContextMenu: false)
                    } label: {
                        Label("Member actions", systemImage: "ellipsis.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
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
                Section("Channel actions") {
                    if model.currentChannel == room.id {
                        Label("Current Channel", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        channelJoinAction(room)
                    }
                    channelFilesAction(room)
                    if !model.reconnecting { ServerInviteCopyButton(address: model.address, channelID: room.id) }
                }
                channelSubscriptionMenu(room)
                Section("Channel Management") { channelManagementActions(room) }
                #else
                if model.currentChannel == room.id {
                    Label("Current Channel", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                } else {
                    Button("Join Channel") { requestJoin(room) }.disabled(model.joining || model.reconnecting)
                }
                channelSubscriptionMenu(room)
                #endif
                if let topic = room.topic, !topic.isEmpty {
                    Section("Channel topic") { Text(verbatim: topic).textSelection(.enabled) }
                }
                ChannelDescription(model: model, room: room).id(room.id)
                #if os(macOS)
                Button("Channel files", systemImage: "folder") { openChannelFiles(room) }
                    .disabled(model.reconnecting || model.fileSession == nil)
                #endif
                DisclosureGroup("Channel info") {
                    LabeledContent("Audio codec", value: room.codec.replacingOccurrences(of: "Opus", with: "Opus "))
                    if !room.audioSupported { Label("Audio unavailable for this codec", systemImage: "speaker.slash") }
                    LabeledContent("Channel type", value: NSLocalizedString(room.kind, comment: "Channel type"))
                    if let power = room.neededTalkPower, power != 0 {
                        LabeledContent("Required talk power") { Text(power, format: .number) }
                    }
                    LabeledContent("Subscription") {
                        if room.subscribed || model.currentChannel == room.id {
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
        } else {
            ContentUnavailableView("Select a channel", systemImage: "bubble.left.and.bubble.right")
        }
    }

    private func inheritedGroupSource(for member: RoomMember, in room: Room) -> String? {
        guard member.channelGroup != nil, let source = member.inheritedChannelGroupFrom, source != 0, source != room.id else { return nil }
        return model.room(source)?.name ?? "#\(source)"
    }

    private var selectedRoom: Room? {
        guard case .channel(let id)? = selection else { return nil }
        return model.room(id)
    }

    private var selectedMember: (member: RoomMember, room: Room)? {
        guard case .member(let target)? = selection else { return nil }
        return findMember(target)
    }

    private func findMember(_ target: MemberSelection) -> (member: RoomMember, room: Room)? {
        guard target.generation == model.generation else { return nil }
        return target.find(in: model.channels)
    }

    private func startPrivateChat(_ member: RoomMember) {
        guard let peer = model.openPrivateChat(member) else { return }
        showChat(peer)
    }

    private func showChat(_ conversation: ChatConversation) {
        chatSelection = conversation
        showingChat = true
        #if os(macOS)
        showingPushToTalk = false
        compactColumn = .detail
        #else
        chatOpenedFromCompactDetail = usesCompactNavigation && compactColumn == .detail
        #endif
    }

    private var location: Location {
        Location(
            serverKey: model.channelTreeServerKey,
            path: model.currentChannel.flatMap { ChannelNode.path(to: $0, in: model.channels) },
            retrying: model.reconnecting
        )
    }

    private var expanded: Set<UInt64> { savedExpansion.union(revealedAncestors) }

    private var channelExpansion: Binding<Set<UInt64>> {
        let key = expansionServerKey
        return Binding(get: { expanded }, set: { next in
            guard key == expansionServerKey, key == model.channelTreeServerKey else { return }
            let previous = expanded
            guard next != previous else { return }
            let closed = previous.subtracting(next).filter { model.room($0) != nil }
            savedExpansion.formUnion(next.subtracting(previous))
            savedExpansion.subtract(closed)
            revealedAncestors.subtract(closed)
            saveExpansion(for: key)
        })
    }

    private var channelExpansionActions: some View {
        let key = expansionServerKey
        return Section {
            Button("Expand All Channels", systemImage: "chevron.down") {
                guard key == expansionServerKey, key == model.channelTreeServerKey else { return }
                var branches = Set<UInt64>()
                func expand(_ nodes: [ChannelNode]) {
                    for node in nodes {
                        if node.isExpandable { branches.insert(node.id) }
                        if let children = node.children { expand(children) }
                    }
                }
                expand(model.channels)
                savedExpansion.formUnion(branches)
                saveExpansion(for: key)
            }
            Button("Collapse All Channels", systemImage: "chevron.up") {
                guard key == expansionServerKey, key == model.channelTreeServerKey else { return }
                savedExpansion.removeAll()
                revealedAncestors.removeAll()
                scrollRequest = nil
                saveExpansion(for: key)
            }
        }
    }

    private func saveExpansion(for key: String?) {
        if let key { model.saveChannelExpansion(savedExpansion, for: key) }
    }

    private func updateLocation(_ location: Location, followingReconnect: Bool) {
        guard !location.retrying else { return }
        if expansionServerKey != location.serverKey {
            expansionServerKey = location.serverKey
            savedExpansion = location.serverKey.flatMap { model.savedChannelExpansion(for: $0) } ?? []
            revealedAncestors = []
            confirmedChannel = nil
            scrollRequest = nil
            #if os(iOS)
            channelViewport.reset()
            #endif
        }
        guard let path = location.path, let id = path.last, id != confirmedChannel else { return }
        let previous = confirmedChannel
        confirmedChannel = id
        let keepBrowsing = followingReconnect && previous != nil && selection != previous.map(SidebarSelection.channel) && selectedRoom != nil
        #if os(iOS)
        let showingChannelList = usesCompactNavigation && compactColumn == .sidebar
        #else
        let showingChannelList = false
        #endif
        locate(id, select: !keepBrowsing && !showingChannelList)
    }

    private func locate(_ id: UInt64, select: Bool = true) {
        guard let path = ChannelNode.path(to: id, in: model.channels) else { return }
        revealedAncestors.formUnion(path)
        if select { selection = .channel(id) }
        scrollRequest = ChannelScrollRequest(serverKey: expansionServerKey, channel: id)
    }

    private func revealCurrent() {
        guard let id = model.currentChannel else { return }
        showingChat = false
        #if os(macOS)
        showingPushToTalk = false
        #endif
        #if os(iOS)
        if usesCompactNavigation {
            showChannelList(at: id)
            return
        }
        #endif
        locate(id)
        compactColumn = .detail
    }

    private func requestJoin(_ room: Room) {
        guard model.currentChannel != room.id, !model.joining, !model.reconnecting else { return }
        if room.passwordRequired { password = ""; lockedRoom = room }
        else { join(room) }
    }

    private func join(_ room: Room, password: String = "") {
        #if os(iOS)
        model.join(room, password: password) {
            guard isSelectedConnection, usesCompactNavigation, selection == .channel(room.id),
                  !showingChat else { return }
            showChannelList(at: room.id)
        }
        #else
        model.join(room, password: password)
        #endif
    }

    #if os(iOS)
    private func showChannelList(at channel: UInt64) {
        selection = nil
        compactColumn = .sidebar
        locate(channel, select: false)
    }
    #endif

    private var selfMember: RoomMember? {
        model.currentRoom?.memberDetails.first(where: \.isSelf)
    }

    private var isSelectedConnection: Bool {
        #if os(macOS)
        let serverTabs = tabs
        #else
        let serverTabs = mobileTabs
        #endif
        return tabSelected && (serverTabs == nil || serverTabs?.selected.model === model)
    }

    private var offlineMessageRecipients: [String: String] {
        var names: [String: String] = [:]
        for (conversation, thread) in model.chat.threads {
            if case .direct(let uid) = conversation, let name = thread.name {
                names[uid] = name
            }
        }
        func addMembers(_ nodes: [ChannelNode]) {
            for node in nodes {
                for member in node.room.memberDetails where !member.isSelf {
                    if let uid = member.uid, !uid.isEmpty { names[uid] = member.name }
                }
                if let children = node.children { addMembers(children) }
            }
        }
        addMembers(model.channels)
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

    private func currentAwayTarget() -> AwayStatusTarget? {
        guard canEditSelf, !updatingAway, let session = model.connectedSession else { return nil }
        return AwayStatusTarget(session: session, generation: model.generation,
                                reasonKey: AwayPreferences.reasonKey(for: model))
    }

    private func isCurrentAwayTarget(_ target: AwayStatusTarget) -> Bool {
        canEditSelf && !updatingAway && model.connectedSession === target.session && model.generation == target.generation
    }

    private func toggleAwayStatus() {
        guard let target = currentAwayTarget(), let member = selfMember else { return }
        if member.awayMessage != nil {
            updateAwayStatus(nil, target: target)
        } else if asksForAwayReason {
            awayTarget = target
        } else {
            let reason = UserDefaults.standard.string(forKey: target.reasonKey) ?? ""
            updateAwayStatus(reason, target: target)
        }
    }

    private func updateAwayStatus(_ reason: String?, target: AwayStatusTarget, disablesPrompt: Bool = false) {
        guard isCurrentAwayTarget(target) else { return }
        updatingAway = true
        Task {
            let failure = await target.session.setAway(reason: reason, generation: target.generation)
            updatingAway = false
            if let failure {
                guard isSelectedConnection, model.connectedSession === target.session,
                      model.generation == target.generation else { return }
                awayError = failure == "ParameterInvalidSize"
                    ? String(localized: "The server rejected the length of the away reason.")
                    : NSLocalizedString(failure, comment: "Away status change error")
            } else if let reason {
                UserDefaults.standard.set(reason, forKey: target.reasonKey)
                if disablesPrompt { asksForAwayReason = false }
            }
        }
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
        let target = TalkPowerTarget(session: session, generation: model.generation, channel: room.id)
        guard isCurrentTalkPowerTarget(target) else { return }
        if member.talkPowerRequest != nil {
            performTalkPowerChange(.request(reason: nil), in: target)
        } else {
            talkPowerRequestTarget = target
        }
    }

    private func canChangeMemberTalkPower(_ member: RoomMember, in room: Room) -> Bool {
        !member.isSelf && member.databaseId != 0 && room.id == model.currentChannel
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
            let target = TalkPowerTarget(session: session, generation: model.generation, channel: room.id)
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
            && model.generation == target.generation && model.currentChannel == target.channel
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
              let session = model.groupPermissionSession, let actorChannel = model.currentChannel,
              let uid = LocalContact.validUID(member.uid) else { return nil }
        return GroupAssignmentKey(session: ObjectIdentifier(session), generation: model.generation,
                                  channel: room.id, actorChannel: actorChannel, actor: .init(actor),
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
                channel: key.channel, generation: key.generation
            )
            guard !Task.isCancelled, groupAssignmentProbe == key else { return }
            let channel = await session.memberGroupAssignmentOptions(
                kind: .channel, clientId: key.recipient.clientID, databaseId: key.recipient.databaseID,
                channel: key.channel, generation: key.generation
            )
            guard !Task.isCancelled, groupAssignmentProbe == key else { return }
            let snapshot = GroupAssignmentAvailability(key: key, server: Set(server.map(\.id)), channel: Set(channel.map(\.id)))
            verifiedGroupAssignment = snapshot.server.isEmpty && snapshot.channel.isEmpty ? nil : snapshot
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func prioritySpeakerPermissionKey(for member: RoomMember, in room: Room) -> PrioritySpeakerPermissionKey? {
        guard isSelectedConnection, !model.joining, room.id == model.currentChannel,
              let session = model.connectedSession, let actor = selfMember, actor.databaseId != 0,
              member.databaseId != 0, let uid = LocalContact.validUID(member.uid) else { return nil }
        return .init(session: ObjectIdentifier(session), generation: model.generation, channel: room.id,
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
                                                                 channel: key.channel, generation: key.generation)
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
            let target = TalkPowerTarget(session: session, generation: model.generation, channel: room.id)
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

    private var whisperControl: WhisperHoldButton? {
        guard isSelectedConnection, let account = whisperAccount, loadedWhisperAccount == account,
              whisperTargets.count > 0 else { return nil }
        let canTalk = model.connectedSession != nil && !model.joining
            && model.currentRoom?.audioSupported == true && model.currentRoom?.localMemberHasTalkPower == true
        return WhisperHoldButton(audio: model.audio, targets: VisibleWhisperTargets(model.channels).active(whisperTargets),
                                 canTalk: canTalk)
    }

    private var whisperAccount: ChatAccount? {
        guard model.connectedSession != nil, let key = model.channelTreeServerKey,
              !model.identityUID.isEmpty else { return nil }
        return ChatAccount(server: key, identity: model.identityUID)
    }

    private func loadWhisperTargets(for account: ChatAccount?) {
        loadedWhisperAccount = account
        whisperTargets = account.map { WhisperTargetSelection.load(for: $0) } ?? .init()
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
                                                                         channel: key.channel, generation: key.generation)
            guard isCurrentTalkPowerTarget(target), !model.joining, let room = model.currentRoom,
                  let member = room.memberDetails.first(where: { $0.clientId == key.recipient.clientID }),
                  prioritySpeakerPermissionKey(for: member, in: room) == key else { return .interrupted }
            guard allowed else { return .permissionDenied(permission: nil) }
        }
        return await target.session.changeTalkPower(change: change, channel: target.channel, generation: target.generation)
    }

    private func isCurrentFileTarget(_ target: ChannelFileTarget) -> Bool {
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

    private func openChannelFiles(_ room: Room) {
        guard tabSelected, !model.reconnecting, let session = model.fileSession else { return }
        fileTarget = ChannelFileTarget(room: room, session: session, serverKey: session.snapshot().serverKey)
    }
}

#if os(macOS)
struct MacConnectionMenu {
    enum Action: CaseIterable {
        case showCurrentChannel, toggleAway, changeNickname, talkPower, whisperTargets, whisperHistory
        case localContacts, myIdentity, usePrivilegeKey, temporaryPasswords, serverProperties, serverMembers
        case managePrivilegeKeys, serverComplaints, saveBookmark, copyServerInvite, offlineMessages
        case toggleChat, togglePushToTalkPanel, toggleSidebar
    }

    let enabled: Set<Action>
    let isAway: Bool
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
        let channelGroupID: UInt64?
        let inheritedChannelGroupFrom: UInt64?

        init(_ member: RoomMember) {
            clientID = member.clientId
            databaseID = member.databaseId
            serverGroupIDs = member.serverGroups.map(\.id).sorted()
            channelGroupID = member.channelGroup?.id
            inheritedChannelGroupFrom = member.inheritedChannelGroupFrom
        }
    }

    let session: ObjectIdentifier
    let generation: UInt64
    let channel: UInt64
    let actor: Member
    let recipient: Member
    let recipientUID: String
}

private struct GroupAssignmentKey: Equatable {
    let session: ObjectIdentifier
    let generation: UInt64
    let channel: UInt64
    let actorChannel: UInt64
    let actor: PrioritySpeakerPermissionKey.Member
    let recipient: PrioritySpeakerPermissionKey.Member
    let recipientUID: String
}

private struct GroupAssignmentAvailability {
    let key: GroupAssignmentKey
    let server: Set<UInt64>
    let channel: Set<UInt64>

    func options(_ kind: GroupKind) -> Set<UInt64> { kind == .server ? server : channel }
}

private struct AwayStatusTarget: Identifiable {
    let id = UUID()
    let session: Session
    let generation: UInt64
    let reasonKey: String
}

private struct AwayReasonForm: View {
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

private struct ChannelDescription: View {
    @ObservedObject var model: ServerModel
    let room: Room
    @State private var loadError: String?
    @State private var loading = false

    var body: some View {
        Section("Channel description") {
            if let description = room.description {
                if description.isEmpty {
                    Text("No channel description").foregroundStyle(.secondary)
                } else {
                    Text(verbatim: description).textSelection(.enabled)
                }
            } else if let loadError {
                Text(loadError).foregroundStyle(.secondary)
                Button("Retry") { Task { await load() } }
                    .disabled(loading || model.reconnecting)
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Loading channel description")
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
        loadError = await model.readChannelDescription(room.id)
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
