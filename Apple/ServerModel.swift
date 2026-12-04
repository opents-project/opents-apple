import Combine
import CryptoKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct ChannelNode: Identifiable {
    let room: Room
    let children: [ChannelNode]?
    var id: UInt64 { room.id }

    static func path(to id: UInt64, in nodes: [ChannelNode]) -> [UInt64]? {
        for node in nodes {
            if node.id == id { return [id] }
            if let path = path(to: id, in: node.children ?? []) { return [node.id] + path }
        }
        return nil
    }

    static func tree(_ rooms: [Room]) -> [ChannelNode] {
        let groups = Dictionary(grouping: rooms, by: \.parent)
        var visited = Set<UInt64>()
        func children(of parent: UInt64) -> [ChannelNode] {
            let siblings = (groups[parent] ?? []).sorted { $0.id < $1.id }
            let following = Dictionary(grouping: siblings, by: \.predecessor)
            var ordered: [ChannelNode] = []
            func appendChain(_ first: Room?) {
                var current = first
                while let room = current, visited.insert(room.id).inserted {
                    let nested = children(of: room.id)
                    ordered.append(ChannelNode(room: room, children: nested.isEmpty ? nil : nested))
                    current = following[room.id]?.first
                }
            }
            appendChain(following[0]?.first)
            for room in siblings where !visited.contains(room.id) { appendChain(room) }
            return ordered
        }
        return children(of: 0)
    }
}

struct HostMessagePrompt: Identifiable, Equatable {
    let id = UUID()
    let server: String
    let serverKey: String
    let message: String
    let generation: UInt64

    var preferenceKey: String {
        SHA256.hash(data: Data((serverKey + "\0" + message).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

enum HostMessagePreferences {
    static let key = "ignoredHostMessages.v1"
    static var hasIgnoredMessages: Bool {
        !(UserDefaults.standard.stringArray(forKey: key) ?? []).isEmpty
    }

    static func contains(_ prompt: HostMessagePrompt) -> Bool {
        UserDefaults.standard.stringArray(forKey: key)?.contains(prompt.preferenceKey) == true
    }

    static func ignore(_ prompt: HostMessagePrompt) {
        var records = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        records.insert(prompt.preferenceKey)
        UserDefaults.standard.set(records.sorted(), forKey: key)
    }
}

@MainActor
final class ServerModel: ObservableObject {
    @Published var address = UserDefaults.standard.string(forKey: "lastServer") ?? ""
    @Published var nickname = UserDefaults.standard.string(forKey: "lastNickname") ?? ServerModel.defaultNickname
    @Published var login = ConnectionLogin()
    @Published var selectedIdentityUID = UserDefaults.standard.string(forKey: "connectionIdentityUID") {
        didSet { UserDefaults.standard.set(selectedIdentityUID, forKey: "connectionIdentityUID") }
    }
    @Published private(set) var identityUID = ""
    @Published private(set) var server = ""
    @Published private(set) var channelTreeServerKey: String?
    @Published private(set) var channels: [ChannelNode] = []
    @Published private(set) var error: String?
    @Published var invitePrivilegeKeyResult: InvitePrivilegeKeyResult?
    @Published private(set) var active = false
    @Published private(set) var reconnecting = false
    @Published private(set) var currentChannel: UInt64?
    @Published private(set) var joining = false
    @Published var joinError: String?
    @Published private(set) var changingSubscription = false
    @Published var subscriptionError: String?
    @Published private(set) var chat = ChatState()
    @Published private(set) var chatSending: ChatConversation?
    @Published private(set) var chatErrors: [ChatConversation: String] = [:]
    @Published private(set) var pendingPokes: [ClientPoke] = []
    @Published private(set) var hostMessagePrompt: HostMessagePrompt?
    private let chatHistory = ChatHistoryStore.shared
    private let contacts = LocalContacts.shared
    private let talkHistory = TalkGroupHistory.shared
    private var talkFilterObservation: AnyCancellable?
    private var talkHistoryObservation: AnyCancellable?
    private var contactsObservation: AnyCancellable?
    private(set) var chatAccount: ChatAccount?
    private var chatObservation: AnyCancellable?
    private var chatReading: ChatConversation?
    private var connectionIdentity: String?

    var unreadChatCount: Int { chat.unreadCount }
    var unreadChat: Bool { unreadChatCount > 0 }
    @Published private(set) var presenceError: String?
    private var manualAwayReason: String?
    private var intercomReturn: UUID?
    private var failedIntercomReturn: UUID?
    private var appliedPresence: ConnectionPresence? = .active
    private var presenceRequest: Task<Void, Never>?
    private var presenceRequestID = UUID()
    private var retryPresenceAt: ContinuousClock.Instant?
    private var presenceRetrySeconds = 2
    private var tabSelected = true
    #if os(macOS)
    @Published private(set) var windowTitle = "OpenTS"
    @Published private(set) var channelGroups: [ListedGroup] = []
    #endif
    private(set) var generation: UInt64 = 0
    let audio = VoiceAudio()
    private let cues = ChannelSounds()
    private let channelTreeDefaults: UserDefaults
    private static let channelExpansionKeyPrefix = "channelTreeExpansion.v1."
    var fileSession: Session? { session }
    var terminationSession: Session? { session }
    private var session: Session?
    private var observer: Task<Void, Never>?
    private var pendingInvitePrivilegeKey: String?

    enum InvitePrivilegeKeyResult {
        case accepted
        case failed(String)
    }

    var connectedSession: Session? { reconnecting || server.isEmpty ? nil : session }
    var groupPermissionSession: Session? { connectedSession }
    var groupPermissionGeneration: UInt64 { generation }

    private static var defaultNickname: String {
        #if os(macOS)
        let name = NSUserName()
        #elseif os(iOS)
        let name = UIDevice.current.name
        #else
        let name = ""
        #endif
        return name.isEmpty ? "OpenTS" : name
    }

    init(channelTreeDefaults: UserDefaults = .standard) {
        self.channelTreeDefaults = channelTreeDefaults
        talkFilterObservation = talkHistory.$filteredSenders.sink { [weak self] senders in
            self?.session?.audio().setFilteredTalkSenders(uids: Array(senders.keys))
        }
        talkHistoryObservation = talkHistory.$revision.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.audio.voice?.clearTalkHistory()
            self.session?.audio().clearTalkHistory()
        }
        contactsObservation = contacts.$entries.sink { [weak self] entries in
            guard let self else { return }
            let blockedUIDs = LocalContacts.blockedUIDs(in: entries)
            self.session?.setBlockedSenders(uids: blockedUIDs)
            self.session?.audio().setBlockedSpeakerUids(uids: blockedUIDs)
            let allowed = self.pendingPokes.filter { poke in
                guard let uid = poke.senderUid else { return true }
                return entries[uid]?.kind != .blocked
            }
            if allowed.count != self.pendingPokes.count { self.pendingPokes = allowed }
        }
    }

    #if os(macOS)
    func updateWindowTitle(_ title: String) {
        if windowTitle != title { windowTitle = title }
    }
    #endif

    func setTabSelected(_ selected: Bool) {
        guard tabSelected != selected else { return }
        tabSelected = selected
        if selected, let chatReading { markChatRead(chatReading) }
        audio.setTabSelected(selected)
        reconcilePresence()
    }

    func savedChannelExpansion(for serverKey: String) -> Set<UInt64>? {
        guard let data = channelTreeDefaults.data(forKey: Self.channelExpansionKeyPrefix + serverKey),
              let ids = try? JSONDecoder().decode([UInt64].self, from: data) else { return nil }
        return Set(ids)
    }

    func saveChannelExpansion(_ ids: Set<UInt64>, for serverKey: String) {
        guard let data = try? JSONEncoder().encode(ids.sorted()) else { return }
        channelTreeDefaults.set(data, forKey: Self.channelExpansionKeyPrefix + serverKey)
    }

    private var diagnosticConnection: Int?
    private(set) var notificationConnectionID = UUID()
    #if os(iOS)
    @Published var pendingChatNavigation: ChatConversation?
    #endif
    private(set) var submittedNickname = ""

    func connect() {
        guard !active else { return }
        guard !ServerInvite.matches(address) else {
            error = String(localized: "Load the TeamSpeak invite link before connecting.")
            return
        }
        error = nil
        invitePrivilegeKeyResult = nil
        let diagnostic = ClientDiagnostics.shared.begin()
        let identity: String
        do { identity = try IdentityStore().forConnection(selectedUID: selectedIdentityUID) }
        catch {
            ClientDiagnostics.shared.record(.identityUnavailable, connection: diagnostic)
            self.error = error.localizedDescription
            return
        }
        diagnosticConnection = diagnostic
        notificationConnectionID = UUID()
        connectionIdentity = storedIdentityUid(credential: identity)
        let destination = address.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingInvitePrivilegeKey = login.takeInvitePrivilegeKey(for: destination)
        let initialNickname = nickname
        submittedNickname = initialNickname
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let connection = Session.withBlockedSenders(
            address: destination, nickname: initialNickname, identity: identity,
            appVersion: appVersion, login: login.coreOptions,
            blockedSenders: LocalContacts.blockedUIDs(in: contacts.entries)
        )
        connection.audio().setFilteredTalkSenders(uids: Array(talkHistory.filteredSenders.keys))
        session = connection
        active = true
        observer = Task { [weak self] in
            var previous: Snapshot?
            while !Task.isCancelled {
                let update = connection.snapshot()
                if let failure = update.error {
                    ClientDiagnostics.shared.record(.connectionFailed, connection: diagnostic)
                    self?.diagnosticConnection = nil
                    self?.disconnect()
                    let hostDisconnect = "The server ended the connection with a host message."
                    if failure == hostDisconnect || failure.hasPrefix(hostDisconnect + "\n") {
                        self?.error = String(localized: "The server ended the connection with a host message.")
                            + failure.dropFirst(hostDisconnect.count)
                    } else {
                        self?.error = NSLocalizedString(failure, comment: "Connection error")
                    }
                    return
                }
                if update != previous {
                    if let self, let voice = self.audio.voice,
                       update.audioGeneration != previous?.audioGeneration
                        || (update.reconnecting && previous?.reconnecting != true) {
                        self.talkHistory.collect(from: voice, server: self.server, serverKey: self.channelTreeServerKey, finish: true)
                    }
                    self?.applySnapshot(update, previous: previous)
                    if update.reconnecting {
                        if previous?.reconnecting != true {
                            ClientDiagnostics.shared.record(.reconnecting, connection: diagnostic)
                            if let self, let previous, !previous.server.isEmpty {
                                ClientNotifications.post(.connectionInterrupted, connectionID: self.notificationConnectionID)
                            }
                            self?.play(.disconnected)
                            self?.audio.disconnect(preservingPreferences: true)
                        }
                    } else if !update.server.isEmpty {
                        if previous?.server.isEmpty != false || previous?.audioGeneration != update.audioGeneration {
                            let reconnected = previous?.reconnecting == true || previous?.server.isEmpty == false
                            ClientDiagnostics.shared.record(reconnected ? .reconnected : .connected, connection: diagnostic)
                            if let self {
                                let voice = connection.audio()
                                voice.setFilteredTalkSenders(uids: Array(self.talkHistory.filteredSenders.keys))
                                voice.setBlockedSpeakerUids(uids: LocalContacts.blockedUIDs(in: self.contacts.entries))
                                self.audio.connect(voice, serverKey: update.serverKey ?? "address:\(destination)")
                            }
                            UserDefaults.standard.set(destination, forKey: "lastServer")
                            UserDefaults.standard.set(initialNickname, forKey: "lastNickname")
                        }
                        self?.refreshTransmission()
                        for cue in ChannelSound.changes(from: previous, to: update) { self?.play(cue) }
                    }
                    previous = update
                }
                self?.receiveChat(connection.takeChat())
                if let self, let voice = self.audio.voice {
                    self.talkHistory.collect(from: voice, server: self.server, serverKey: self.channelTreeServerKey)
                }
                if !update.reconnecting, !update.server.isEmpty {
                    self?.reconcilePresence()
                    self?.redeemInvitePrivilegeKey(on: connection, generation: update.audioGeneration)
                    self?.receivePokes(connection.takePokes(generation: update.audioGeneration))
                    if let message = connection.takeHostMessage(generation: update.audioGeneration),
                       let key = update.serverKey {
                        let prompt = HostMessagePrompt(server: update.server, serverKey: key,
                                                       message: message, generation: update.audioGeneration)
                        if !HostMessagePreferences.contains(prompt) { self?.hostMessagePrompt = prompt }
                    }
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    private func redeemInvitePrivilegeKey(on connection: Session, generation: UInt64) {
        guard connectedSession === connection, self.generation == generation,
              pendingInvitePrivilegeKey != nil else { return }
        Task { [weak self] in
            guard self?.connectedSession === connection, self?.generation == generation,
                  let key = self?.pendingInvitePrivilegeKey else { return }
            self?.pendingInvitePrivilegeKey = nil
            let failure = await connection.redeemPrivilegeKey(key: key, generation: generation)
            guard let self, self.session === connection else { return }
            if let failure {
                self.invitePrivilegeKeyResult = .failed(NSLocalizedString(failure, comment: "Invite privilege key error"))
            } else {
                self.invitePrivilegeKeyResult = .accepted
            }
        }
    }

    var currentRoom: Room? { currentChannel.flatMap { room($0) } }

    func room(_ id: UInt64) -> Room? { channelNode(id)?.room }

    func hasSubchannels(_ id: UInt64) -> Bool { channelNode(id)?.children?.isEmpty == false }

    private func channelNode(_ id: UInt64) -> ChannelNode? {
        func lookup(_ nodes: [ChannelNode]) -> ChannelNode? {
            for node in nodes {
                if node.id == id { return node }
                if let children = node.children, let match = lookup(children) { return match }
            }
            return nil
        }
        return lookup(channels)
    }

    func applySnapshot(_ update: Snapshot, previous: Snapshot?) {
        if update.audioGeneration != generation || (update.reconnecting && !reconnecting) {
            resetPresenceRequest()
        }
        if update.audioGeneration != generation || update.reconnecting {
            if !pendingPokes.isEmpty { pendingPokes = [] }
            hostMessagePrompt = nil
        }
        generation = update.audioGeneration
        reconnecting = update.reconnecting
        #if os(macOS)
        let nextChannelGroups = update.reconnecting ? [] : update.channelGroups
        if channelGroups != nextChannelGroups { channelGroups = nextChannelGroups }
        #endif
        // Keep the last confirmed channel tree on screen during the retry window.
        if !update.reconnecting && !update.server.isEmpty {
            server = update.server
            if channelTreeServerKey != update.serverKey { channelTreeServerKey = update.serverKey }
            identityUID = update.identityUid
            if let key = update.serverKey, !update.identityUid.isEmpty {
                loadChat(ChatAccount(server: key, identity: update.identityUid))
            }
            currentChannel = update.currentChannel
            if update.rooms != previous?.rooms {
                channels = ChannelNode.tree(update.rooms)
            }
        }
        refreshTransmission()
    }

    private func refreshTransmission() {
        let room = currentRoom
        audio.updateTransmissionChannel(reconnecting || joining ? nil : currentChannel)
        let allowed = room?.audioSupported == true && room?.localMemberHasTalkPower == true
        audio.setChannelAllowsTransmission(!reconnecting && !joining && allowed)
    }

    var confirmedSelfMember: RoomMember? {
        currentRoom?.memberDetails.first(where: \.isSelf)
    }

    func setManualAwayReason(_ reason: String?) {
        guard manualAwayReason != reason else { return }
        manualAwayReason = reason
        presenceError = nil
        audio.setManualAway(reason != nil)
        reconcilePresence()
    }

    private var desiredPresence: ConnectionPresence {
        .desired(isSelected: tabSelected, manualReason: manualAwayReason, temporarilyReturned: intercomReturn != nil)
    }

    func waitForIntercomReturn(_ hold: UUID, session: Session, generation: UInt64) async -> Bool {
        guard connectedSession === session, self.generation == generation,
              intercomReturn == nil || intercomReturn == hold else { return false }
        intercomReturn = hold
        reconcilePresence()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !Task.isCancelled, ContinuousClock.now < deadline,
              intercomReturn == hold, failedIntercomReturn != hold,
              connectedSession === session, self.generation == generation {
            if presenceRequest == nil, appliedPresence == .active,
               let member = confirmedSelfMember, member.awayMessage == nil {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { break }
        }
        endIntercomReturn(hold)
        return false
    }

    func endIntercomReturn(_ hold: UUID) {
        guard intercomReturn == hold else { return }
        intercomReturn = nil
        failedIntercomReturn = nil
        reconcilePresence()
    }

    func cancelIntercomReturn() {
        if let intercomReturn { endIntercomReturn(intercomReturn) }
    }

    private func reconcilePresence() {
        guard presenceRequest == nil, let session = connectedSession, confirmedSelfMember != nil,
              retryPresenceAt.map({ ContinuousClock.now >= $0 }) ?? true else { return }
        let intent = desiredPresence
        guard appliedPresence != intent else { return }
        if let intercomReturn, failedIntercomReturn == intercomReturn { return }
        let returnHold = intercomReturn
        let generation = self.generation
        let requestID = UUID()
        presenceRequestID = requestID
        presenceRequest = Task { [weak self] in
            let error: String?
            switch intent {
            case .active:
                error = await session.setAutomaticAway(away: false, generation: generation)
            case .automaticAway:
                error = await session.setAutomaticAway(away: true, generation: generation)
            case .manualAway(let reason):
                error = await session.setAway(reason: reason, generation: generation)
            }
            guard let self, self.presenceRequestID == requestID else { return }
            self.presenceRequest = nil
            guard self.connectedSession === session, self.generation == generation else { return }
            if let error {
                // A timeout may have changed the server without delivering an acknowledgement.
                self.appliedPresence = nil
                self.retryPresenceAt = ContinuousClock.now.advanced(by: .seconds(self.presenceRetrySeconds))
                self.presenceRetrySeconds = min(self.presenceRetrySeconds * 2, 30)
                if intent == .active, let returnHold, self.intercomReturn == returnHold {
                    // This press does not retry a rejected temporary return.
                    self.failedIntercomReturn = returnHold
                }
                if intent == self.desiredPresence, case .manualAway = intent {
                    self.presenceError = error == "ParameterInvalidSize"
                        ? String(localized: "The server rejected the length of the away reason.")
                        : NSLocalizedString(error, comment: "Away status change error")
                }
            } else {
                self.appliedPresence = intent
                self.retryPresenceAt = nil
                self.presenceRetrySeconds = 2
                self.presenceError = nil
            }
            self.reconcilePresence()
        }
    }

    private func resetPresenceRequest() {
        intercomReturn = nil
        failedIntercomReturn = nil
        presenceRequestID = UUID()
        presenceRequest?.cancel()
        presenceRequest = nil
        appliedPresence = .active
        retryPresenceAt = nil
        presenceRetrySeconds = 2
        presenceError = nil
    }

    func readChannelDescription(_ id: UInt64) async -> String? {
        let failure = await changeChannel(.readDescription(channel: id), generation: generation)
        return failure.map { NSLocalizedString($0, comment: "Channel description request error") }
    }

    func changeChannel(_ change: ChannelChange, generation expected: UInt64) async -> String? {
        guard let session, !reconnecting, generation == expected else { return String(localized: "Connection interrupted") }
        return await session.changeChannel(change: change, generation: expected)
    }

    func changeNickname(_ name: String, session target: Session, generation expected: UInt64) async -> String? {
        guard connectedSession === target, generation == expected else { return "Connection interrupted" }
        let failure = await target.changeNickname(nickname: name, generation: expected)
        if failure == nil, session === target, generation == expected { nickname = name }
        return failure
    }

    func changeChannelSubscription(_ channel: UInt64, subtree: Bool, subscribed: Bool, generation expected: UInt64) {
        guard tabSelected, let session = connectedSession, generation == expected,
              !changingSubscription, room(channel) != nil else { return }
        changingSubscription = true
        subscriptionError = nil
        Task {
            let failure = await session.changeChannelSubscription(channel: channel, subtree: subtree,
                                                                  subscribed: subscribed, generation: expected)
            guard self.session === session else { return }
            changingSubscription = false
            guard generation == expected, !reconnecting, tabSelected else { return }
            subscriptionError = failure?.userMessage
        }
    }

    func join(_ room: Room, password: String = "", onJoined: (() -> Void)? = nil) {
        guard let session, !reconnecting, !joining, currentChannel != room.id else { return }
        let expectedGeneration = generation
        joining = true
        refreshTransmission()
        joinError = nil
        Task {
            let failure = await session.joinChannel(channel: room.id, password: password)
            guard self.session === session else { return }
            joining = false
            refreshTransmission()
            joinError = failure?.userMessage
            if failure == nil, generation == expectedGeneration, !reconnecting { onJoined?() }
        }
    }

    private func play(_ cue: ChannelSound) {
        guard audio.output else { return }
        #if os(macOS)
        cues.play(cue, outputDeviceUID: audio.devices.actual[.output]?.uid)
        #else
        cues.play(cue)
        #endif
    }

    private func loadChat(_ account: ChatAccount) {
        guard chatAccount != account else { return }
        chatAccount = account
        chatReading = nil
        chatErrors = [:]
        chatSending = nil
        chat = chatHistory.load(account)
        chatObservation = chatHistory.observe(account) { [weak self] in self?.chat = $0 }
    }

    private func receiveChat(_ batch: [ChatLine], notify: Bool = true) {
        guard let identity = connectionIdentity, !batch.isEmpty else { return }
        for (serverKey, lines) in Dictionary(grouping: batch, by: \.serverKey) where !serverKey.isEmpty {
            let account = ChatAccount(server: serverKey, identity: identity)
            let current = account == chatAccount
            let reading = current && tabSelected ? chatReading : nil
            var names: [ChatConversation: String] = [:]
            if current {
                for line in lines {
                    switch line.scope {
                    case .channel(let id):
                        names[.channel(id: id)] = room(id)?.name
                    case .direct(_, let uid) where line.outgoing:
                        names[.direct(uid: uid)] = chatMember(uid)?.name
                    default: break
                    }
                }
            }
            chatHistory.update(account) { $0.receive(lines, reading: reading, names: names) }
            if current && notify {
                for (kind, chat) in ClientNotificationKind.incomingChatTargets(in: lines, isBlocked: contacts.isBlocked) {
                    ClientNotifications.post(kind, connectionID: notificationConnectionID, chat: chat)
                }
            }
        }
    }

    private func chatMember(_ uid: String) -> RoomMember? {
        func lookup(_ nodes: [ChannelNode]) -> RoomMember? {
            for node in nodes {
                if let member = node.room.memberDetails.first(where: { $0.uid == uid && !$0.isSelf }) { return member }
                if let children = node.children, let member = lookup(children) { return member }
            }
            return nil
        }
        return lookup(channels)
    }

    private func chatTarget(_ conversation: ChatConversation) -> ChatScope? {
        switch conversation {
        case .server:
            return .server
        case .channel(let id):
            return id == currentChannel ? .channel(id: id) : nil
        case .direct(let uid):
            return chatMember(uid).map { .direct(clientId: $0.clientId, uid: uid) }
        }
    }

    func openPrivateChat(_ member: RoomMember) -> ChatConversation? {
        guard let account = chatAccount, let uid = member.uid, !uid.isEmpty else { return nil }
        let conversation = ChatConversation.direct(uid: uid)
        chatHistory.update(account) { $0.name(conversation, member.name) }
        return conversation
    }

    func setChatDraft(_ text: String, for conversation: ChatConversation, account: ChatAccount) {
        guard chatAccount == account, (chat[conversation].draft ?? "") != text else { return }
        chatHistory.update(account) { state in
            state.setDraft(text, for: conversation)
            if case .channel(let id) = conversation, let room = room(id) { state.name(conversation, room.name) }
        }
    }

    func setChatReading(_ conversation: ChatConversation, account: ChatAccount, reading: Bool) {
        guard chatAccount == account else { return }
        if reading {
            chatReading = conversation
            if tabSelected { markChatRead(conversation) }
        } else if chatReading == conversation {
            chatReading = nil
        }
    }

    private func markChatRead(_ conversation: ChatConversation) {
        guard let account = chatAccount, chat[conversation].unread > 0 else { return }
        chatHistory.update(account) { $0.markRead(conversation) }
    }

    func canSendChat(_ conversation: ChatConversation) -> Bool {
        connectedSession != nil && chatTarget(conversation) != nil
    }

    func sendChat(_ conversation: ChatConversation, account: ChatAccount) {
        let draft = chat[conversation]
        guard chatAccount == account, let session = connectedSession, chatSending == nil,
              let scope = chatTarget(conversation), let text = draft.draft,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let draftRevision = draft.draftRevision
        let expected = generation
        chatSending = conversation
        chatErrors[conversation] = nil
        Task {
            let failure = await session.sendChat(scope: scope, text: text, generation: expected)
            if failure == nil {
                chatHistory.update(account) { $0.clearSentDraft(for: conversation, revision: draftRevision) }
            }
            guard self.session === session, chatAccount == account else { return }
            receiveChat(session.takeChat())
            chatSending = nil
            chatErrors[conversation] = failure.map { NSLocalizedString($0, comment: "Chat delivery error") }
        }
    }

    private func receivePokes(_ pokes: [ClientPoke]) {
        let visible = pokes.filter { !contacts.isBlocked($0.senderUid) }
        guard !visible.isEmpty else { return }
        pendingPokes = Array((pendingPokes + visible).suffix(20))
        ClientNotifications.post(.poke, connectionID: notificationConnectionID)
    }

    func dismissPoke() {
        if !pendingPokes.isEmpty { pendingPokes.removeFirst() }
    }

    func acknowledgeHostMessage(_ prompt: HostMessagePrompt, ignore: Bool) {
        guard hostMessagePrompt == prompt, generation == prompt.generation,
              !reconnecting, channelTreeServerKey == prompt.serverKey else { return }
        if ignore { HostMessagePreferences.ignore(prompt) }
        hostMessagePrompt = nil
    }

    func disconnect() {
        resetPresenceRequest()
        if let diagnosticConnection {
            ClientDiagnostics.shared.record(.disconnected, connection: diagnosticConnection)
            self.diagnosticConnection = nil
        }
        if let session {
            receiveChat(session.takeChat(), notify: false)
        }
        if let voice = audio.voice { talkHistory.collect(from: voice, server: server, serverKey: channelTreeServerKey, finish: true) }
        chatAccount = nil
        chatObservation = nil
        chatReading = nil
        connectionIdentity = nil
        chat = ChatState()
        chatSending = nil
        chatErrors = [:]
        pendingPokes = []
        hostMessagePrompt = nil
        pendingInvitePrivilegeKey = nil
        invitePrivilegeKeyResult = nil
        #if os(macOS)
        updateWindowTitle("OpenTS")
        channelGroups = []
        #endif
        if !server.isEmpty && !reconnecting { play(.disconnected) }
        audio.disconnect()
        joining = false
        joinError = nil
        changingSubscription = false
        subscriptionError = nil
        currentChannel = nil
        observer?.cancel()
        observer = nil
        session?.disconnect()
        session = nil
        active = false
        reconnecting = false
        server = ""
        channelTreeServerKey = nil
        channels = []
    }
}

extension JoinFailure {
    var userMessage: String {
        switch self {
        case .permissionDenied(let permission):
            if let permission {
                return String(localized: "Your identity lacks permission to join this channel (permission ID: \(String(permission))).")
            }
            return String(localized: "Your identity lacks permission to join this channel.")
        case .serverRejected(let code, let reason):
            return String(localized: "The server declined the channel change: \(reason) (error code: \(String(code))).")
        case .other(let message):
            return NSLocalizedString(message, comment: "Channel error")
        }
    }
}

extension SubscriptionFailure {
    var userMessage: String {
        switch self {
        case .permissionDenied(let permission):
            if let permission {
                return String(localized: "The server denied this subscription change (permission ID: \(String(permission))).")
            }
            return String(localized: "The server denied this subscription change.")
        case .serverRejected(let code, let reason):
            return String(localized: "The server declined the subscription change: \(reason) (error code: \(String(code))).")
        case .notConfirmed:
            return String(localized: "The server did not confirm all subscription changes.")
        case .interrupted:
            return String(localized: "Connection interrupted")
        case .busy:
            return String(localized: "A subscription change is already in progress.")
        case .unavailable:
            return String(localized: "This channel is no longer available.")
        case .other(let message):
            return NSLocalizedString(message, comment: "Channel subscription error")
        }
    }
}
