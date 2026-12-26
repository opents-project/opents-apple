import Combine
import CryptoKit
import Network
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Store only exceptions so newly populated rooms follow the server's default.
struct RoomExpansion: Codable, Equatable {
    var defaultOpen = true
    var exceptions: Set<UInt64> = []

    func contains(_ id: UInt64) -> Bool {
        defaultOpen != exceptions.contains(id)
    }

    mutating func setOpen(_ open: Bool, for id: UInt64) {
        if open == defaultOpen { exceptions.remove(id) }
        else { exceptions.insert(id) }
    }
}

struct RoomNode: Identifiable {
    let room: Room
    let children: [RoomNode]?
    var id: UInt64 { room.id }
    let search: RoomSearchMatch.Cache
    private let sourceIndex: Int

    static func path(to id: UInt64, in nodes: [RoomNode]) -> [UInt64]? {
        for node in nodes {
            if node.id == id { return [id] }
            if let path = path(to: id, in: node.children ?? []) { return [node.id] + path }
        }
        return nil
    }

    static func tree(_ rooms: [Room], reusing previous: [RoomNode] = []) -> [RoomNode] {
        // Member state updates normally leave the entire room ordering intact.
        var refreshed = 0
        func refresh(_ nodes: [RoomNode]) -> [RoomNode]? {
            var result: [RoomNode] = []
            result.reserveCapacity(nodes.count)
            for node in nodes {
                guard rooms.indices.contains(node.sourceIndex) else { return nil }
                let room = rooms[node.sourceIndex]
                guard room.id == node.id, room.parent == node.room.parent,
                      room.predecessor == node.room.predecessor else { return nil }
                var children: [RoomNode]?
                if let nested = node.children {
                    guard let updated = refresh(nested) else { return nil }
                    children = updated
                }
                let sameNames = room.name == node.room.name
                    && room.memberDetails.count == node.room.memberDetails.count
                    && room.memberDetails.indices.allSatisfy {
                        room.memberDetails[$0].name == node.room.memberDetails[$0].name
                    }
                result.append(RoomNode(room: room, children: children,
                                       search: sameNames ? node.search : .init(), sourceIndex: node.sourceIndex))
                refreshed += 1
            }
            return result
        }
        if !previous.isEmpty, let updated = refresh(previous), refreshed == rooms.count { return updated }

        let groups = Dictionary(grouping: rooms.indices, by: { rooms[$0].parent })
        var visited = Set<UInt64>()
        func children(of parent: UInt64) -> [RoomNode] {
            guard let indices = groups[parent] else { return [] }
            let siblings = indices.sorted { rooms[$0].id < rooms[$1].id }
            let following = Dictionary(grouping: siblings, by: { rooms[$0].predecessor })
            var ordered: [RoomNode] = []
            func appendChain(_ first: Int?) {
                var current = first
                while let index = current, visited.insert(rooms[index].id).inserted {
                    let room = rooms[index]
                    let nested = children(of: room.id)
                    ordered.append(RoomNode(room: room, children: nested.isEmpty ? nil : nested,
                                            search: .init(), sourceIndex: index))
                    current = following[room.id]?.first
                }
            }
            appendChain(following[0]?.first)
            for index in siblings where !visited.contains(rooms[index].id) { appendChain(index) }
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
    @Published private(set) var roomTreeServerKey: String?
    @Published private(set) var rooms: [RoomNode] = []
    @Published private(set) var error: String?
    @Published var invitePrivilegeKeyResult: InvitePrivilegeKeyResult?
    @Published private(set) var active = false
    @Published private(set) var reconnecting = false {
        didSet {
            if !reconnecting && retryInBackground { retryInBackground = false }
        }
    }
    @Published private(set) var retryInBackground = false

    func continueRetryInBackground() {
        if reconnecting { retryInBackground = true }
    }

    @Published private(set) var currentRoomID: UInt64?
    @Published private(set) var joining = false
    @Published var joinError: String?
    @Published private(set) var changingSubscription = false
    @Published var subscriptionError: String?
    @Published private(set) var chat = ChatState()
    @Published private(set) var chatSending: ChatConversation?
    @Published private(set) var chatErrors: [ChatConversation: String] = [:]
    weak var pokeInbox: PokeInbox?
    @Published private(set) var hostMessagePrompt: HostMessagePrompt?
    private let chatHistory = ChatHistoryStore.shared
    private let contacts = LocalContacts.shared
    private let talkHistory = TalkGroupHistory.shared
    private var liveIntercomMuteObservation: AnyCancellable?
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
    @Published private(set) var roomGroups: [ListedGroup] = []
    #endif
    private(set) var generation: UInt64 = 0
    let audio = VoiceAudio()
    private var memberVolume = MemberPlaybackVolume(serverKey: nil)

    func setMemberMix(_ mix: SpeakerMix, for member: RoomMember, voice: Voice) {
        guard voice === audio.voice, !reconnecting else { return }
        memberVolume.setMix(mix, for: member, voice: voice)
    }

    private let cues = RoomSounds()
    private var lastPokeCue: ContinuousClock.Instant?
    private let roomTreeDefaults: UserDefaults
    private static let roomExpansionKeyPrefix = "roomTreeExpansion.v1."
    var fileSession: Session? { session }
    var terminationSession: Session? { session }
    private var session: Session?
    private var networkMonitor: NWPathMonitor?
    var reconnectStatus: ReconnectStatus? { reconnecting ? session?.reconnectStatus() : nil }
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

    init(roomTreeDefaults: UserDefaults = .standard) {
        self.roomTreeDefaults = roomTreeDefaults
        liveIntercomMuteObservation = talkHistory.$mutedLiveSenders.sink { [weak self] senders in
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
            self.pokeInbox?.removeBlocked(Set(blockedUIDs))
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

    func savedRoomExpansion(for serverKey: String) -> RoomExpansion? {
        guard let data = roomTreeDefaults.data(forKey: Self.roomExpansionKeyPrefix + serverKey) else { return nil }
        let decoder = JSONDecoder()
        if let preference = try? decoder.decode(RoomExpansion.self, from: data) { return preference }
        // Legacy arrays list expanded IDs. An empty array means an explicit collapse-all.
        guard let ids = try? decoder.decode(Set<UInt64>.self, from: data) else { return nil }
        return RoomExpansion(defaultOpen: false, exceptions: ids)
    }

    func saveRoomExpansion(_ preference: RoomExpansion, for serverKey: String) {
        guard let data = try? JSONEncoder().encode(preference) else { return }
        roomTreeDefaults.set(data, forKey: Self.roomExpansionKeyPrefix + serverKey)
    }

    private var diagnosticConnection: Int?
    private(set) var notificationConnectionID = UUID()
    private(set) var intercomNotificationID = UUID()
    @Published var pendingIntercomNavigation: UUID?
    @Published var pendingChatNavigation: ChatConversation?
    private(set) var submittedNickname = ""
    private(set) var submittedIdentityUID: String?

    func connect() {
        guard !active else { return }
        guard !ServerInvite.matches(address) else {
            error = String(localized: "Load the TeamSpeak invite link before connecting.")
            return
        }
        error = nil
        invitePrivilegeKeyResult = nil
        let diagnostic = ClientDiagnostics.shared.begin()
        let requestedIdentityUID = selectedIdentityUID
        let identity: String
        do { identity = try IdentityStore().forConnection(selectedUID: requestedIdentityUID) }
        catch {
            ClientDiagnostics.shared.record(.identityUnavailable, connection: diagnostic)
            self.error = error.localizedDescription
            return
        }
        diagnosticConnection = diagnostic
        notificationConnectionID = UUID()
        connectionIdentity = storedIdentityUid(credential: identity)
        submittedIdentityUID = requestedIdentityUID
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
        connection.audio().setFilteredTalkSenders(uids: Array(talkHistory.mutedLiveSenders.keys))
        session = connection
        // Deliver every path change, including a direct Wi-Fi to cellular handoff.
        // A path that requires a connection can be activated by the retry itself.
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak connection] path in
            connection?.networkChanged(available: path.status != .unsatisfied)
        }
        networkMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "org.opents.connection.path"))
        active = true
        observer = Task { [weak self] in
            var revision: UInt64?
            var previous: Snapshot?
            while !Task.isCancelled {
                let change = connection.snapshotIfChanged(after: revision)
                guard let update = change?.snapshot ?? previous else { return }
                if let change { revision = change.revision }
                if let failure = update.error {
                    ClientDiagnostics.shared.record(.connectionFailed, connection: diagnostic)
                    self?.diagnosticConnection = nil
                    let kicked = change?.selfMovement == SoundEvent.kicked.rawValue
                    self?.disconnect(sound: kicked ? .kicked : .lost)
                    let hostDisconnect = "The server ended the connection with a host message."
                    if kicked {
                        self?.error = String(localized: "Kicked from server") + "\n" + failure
                    } else if failure == hostDisconnect || failure.hasPrefix(hostDisconnect + "\n") {
                        self?.error = String(localized: "The server ended the connection with a host message.")
                            + failure.dropFirst(hostDisconnect.count)
                    } else {
                        self?.error = NSLocalizedString(failure, comment: "Connection error")
                    }
                    return
                }
                if change != nil, update != previous {
                    if let self, let voice = self.audio.voice,
                       update.audioGeneration != previous?.audioGeneration
                        || (update.reconnecting && previous?.reconnecting != true) {
                        self.talkHistory.collect(from: voice, server: self.server, serverKey: self.roomTreeServerKey, finish: true)
                    }
                    self?.applySnapshot(update, previous: previous)
                    if update.reconnecting {
                        if previous?.reconnecting != true {
                            ClientDiagnostics.shared.record(.reconnecting, connection: diagnostic)
                            if let self, let previous, !previous.server.isEmpty {
                                ClientNotifications.post(.connectionInterrupted, connectionID: self.notificationConnectionID)
                                self.audio.signalSound(.lost)
                            }
                            self?.audio.disconnect(preservingPreferences: true)
                        }
                    } else if !update.server.isEmpty {
                        let newSession = previous?.server.isEmpty != false || previous?.audioGeneration != update.audioGeneration
                        if newSession {
                            let reconnected = previous?.reconnecting == true || previous?.server.isEmpty == false
                            ClientDiagnostics.shared.record(reconnected ? .reconnected : .connected, connection: diagnostic)
                            if let self {
                                let voice = connection.audio()
                                voice.setFilteredTalkSenders(uids: Array(self.talkHistory.mutedLiveSenders.keys))
                                voice.setBlockedSpeakerUids(uids: LocalContacts.blockedUIDs(in: self.contacts.entries))
                                self.memberVolume = MemberPlaybackVolume(serverKey: update.serverKey)
                                self.memberVolume.restore(in: update.rooms, voice: voice)
                                self.audio.connect(voice, serverKey: update.serverKey ?? "address:\(destination)")
                                self.audio.signalSound(reconnected ? .reconnected : .connected)
                            }
                            UserDefaults.standard.set(destination, forKey: "lastServer")
                            UserDefaults.standard.set(initialNickname, forKey: "lastNickname")
                        }
                        self?.refreshTransmission()
                        if !newSession {
                            for cue in RoomSound.changes(from: previous, to: update) {
                                if cue == .roomChanged, let reason = change?.selfMovement,
                                   let event = SoundEvent(rawValue: reason), event == .moved || event == .kicked {
                                    self?.audio.signalSound(event)
                                } else {
                                    self?.play(cue)
                                }
                            }
                        }
                    }
                    previous = update
                }
                // Inboxes and audio advance independently of room state.
                self?.receiveChat(connection.takeChat())
                if let self, let voice = self.audio.voice {
                    if self.talkHistory.collect(from: voice, server: self.server, serverKey: self.roomTreeServerKey,
                                                isBlocked: self.contacts.isBlocked), self.connectedSession != nil {
                        ClientNotifications.post(.intercom, connectionID: self.intercomNotificationID)
                    }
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

    var currentRoom: Room? { currentRoomID.flatMap { room($0) } }

    func room(_ id: UInt64) -> Room? { roomNode(id)?.room }

    func hasSubrooms(_ id: UInt64) -> Bool { roomNode(id)?.children?.isEmpty == false }

    private func roomNode(_ id: UInt64) -> RoomNode? {
        func lookup(_ nodes: [RoomNode]) -> RoomNode? {
            for node in nodes {
                if node.id == id { return node }
                if let children = node.children, let match = lookup(children) { return match }
            }
            return nil
        }
        return lookup(rooms)
    }

    func applySnapshot(_ update: Snapshot, previous: Snapshot?) {
        if update.audioGeneration != generation || (update.reconnecting && !reconnecting) {
            resetPresenceRequest()
            pokeInbox?.remove(connectionID: notificationConnectionID)
            pendingChatNavigation = nil
            pendingIntercomNavigation = nil
            intercomNotificationID = UUID()
        }
        if update.audioGeneration != generation || update.reconnecting {
            hostMessagePrompt = nil
        }
        generation = update.audioGeneration
        reconnecting = update.reconnecting
        #if os(macOS)
        let nextRoomGroups = update.reconnecting ? [] : update.roomGroups
        if roomGroups != nextRoomGroups { roomGroups = nextRoomGroups }
        #endif
        // Keep the last confirmed room tree on screen during the retry window.
        if !update.reconnecting && !update.server.isEmpty {
            server = update.server
            if roomTreeServerKey != update.serverKey { roomTreeServerKey = update.serverKey }
            identityUID = update.identityUid
            if let key = update.serverKey, !update.identityUid.isEmpty {
                loadChat(ChatAccount(server: key, identity: update.identityUid))
            }
            currentRoomID = update.currentRoom
            let roomsChanged = update.rooms != previous?.rooms
            if let previous, !previous.server.isEmpty, previous.audioGeneration == update.audioGeneration,
               let voice = audio.voice, roomsChanged || previous.serverKey != update.serverKey {
                if previous.serverKey != update.serverKey {
                    memberVolume = MemberPlaybackVolume(serverKey: update.serverKey)
                }
                memberVolume.restore(in: update.rooms, voice: voice)
            }
            if roomsChanged {
                rooms = RoomNode.tree(update.rooms, reusing: rooms)
            }
            if roomsChanged || update.server != previous?.server || update.currentRoom != previous?.currentRoom {
                pokeInbox?.refresh()
            }
        }
        refreshTransmission()
    }

    private func refreshTransmission() {
        let room = currentRoom
        audio.updateTransmissionRoom(reconnecting || joining ? nil : currentRoomID)
        let allowed = room?.audioSupported == true && room?.localMemberHasTalkPower == true
        audio.setRoomAllowsTransmission(!reconnecting && !joining && allowed)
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

    func readRoomDescription(_ id: UInt64) async -> String? {
        let failure = await changeRoom(.readDescription(room: id), generation: generation)
        return failure.map { NSLocalizedString($0, comment: "Room description request error") }
    }

    func changeRoom(_ change: RoomChange, generation expected: UInt64) async -> String? {
        guard let session, !reconnecting, generation == expected else { return String(localized: "Connection interrupted") }
        return await session.changeRoom(change: change, generation: expected)
    }

    func changeNickname(_ name: String, session target: Session, generation expected: UInt64) async -> String? {
        guard connectedSession === target, generation == expected else { return "Connection interrupted" }
        let failure = await target.changeNickname(nickname: name, generation: expected)
        if failure == nil, session === target, generation == expected { nickname = name }
        return failure
    }

    func changeRoomSubscription(_ roomID: UInt64, subtree: Bool, subscribed: Bool, generation expected: UInt64) {
        guard tabSelected, let session = connectedSession, generation == expected,
              !changingSubscription, room(roomID) != nil else { return }
        changingSubscription = true
        subscriptionError = nil
        Task {
            let failure = await session.changeRoomSubscription(room: roomID, subtree: subtree,
                                                                  subscribed: subscribed, generation: expected)
            guard self.session === session else { return }
            changingSubscription = false
            guard generation == expected, !reconnecting, tabSelected else { return }
            if case .permissionDenied? = failure { audio.signalSound(.permissionDenied) }
            subscriptionError = failure?.userMessage
        }
    }

    func join(_ room: Room, password: String = "", onJoined: (() -> Void)? = nil) {
        guard let session, !reconnecting, !joining, currentRoomID != room.id else { return }
        let expectedGeneration = generation
        joining = true
        refreshTransmission()
        joinError = nil
        Task {
            let failure = await session.joinRoom(room: room.id, password: password)
            guard self.session === session else { return }
            joining = false
            refreshTransmission()
            if generation == expectedGeneration, !reconnecting, case .permissionDenied? = failure {
                audio.signalSound(.permissionDenied)
            }
            joinError = failure?.userMessage
            if failure == nil, generation == expectedGeneration, !reconnecting { onJoined?() }
        }
    }

    private func play(_ cue: RoomSound) {
        #if os(macOS)
        guard audio.allowsRoomSounds else { return }
        cues.play(cue, outputDeviceUID: audio.devices.actual[.output]?.uid)
        #else
        guard audio.output else { return }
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
                    case .room(let id):
                        names[.room(id: id)] = room(id)?.name
                    case .direct(_, let uid) where line.outgoing:
                        names[.direct(uid: uid)] = chatMember(uid)?.name
                    default: break
                    }
                }
            }
            chatHistory.update(account) { $0.receive(lines, reading: reading, names: names) }
            if current && notify {
                for (kind, chat) in ClientNotificationKind.incomingChatTargets(in: lines, isBlocked: contacts.isBlocked) {
                    switch chat {
                    case .direct: audio.signalSound(.privateMessage)
                    case .room: audio.signalSound(.roomMessage)
                    case .server: audio.signalSound(.serverMessage)
                    }
                    // post checks activity and notification preferences independently of audio.
                    ClientNotifications.post(kind, connectionID: notificationConnectionID, chat: chat)
                }
            }
        }
    }

    var privateChatRecipients: [RoomMember] {
        guard connectedSession != nil, chatAccount != nil else { return [] }
        var members: [String: RoomMember] = [:]
        func collect(_ nodes: [RoomNode]) {
            for node in nodes {
                for member in node.room.memberDetails where !member.isSelf {
                    if let uid = member.uid, !uid.isEmpty, uid != identityUID, members[uid] == nil {
                        members[uid] = member
                    }
                }
                if let children = node.children { collect(children) }
            }
        }
        collect(rooms)
        return members.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.clientId < $1.clientId : order == .orderedAscending
        }
    }

    private func chatMember(_ uid: String) -> RoomMember? {
        func lookup(_ nodes: [RoomNode]) -> RoomMember? {
            for node in nodes {
                if let member = node.room.memberDetails.first(where: { $0.uid == uid && !$0.isSelf }) { return member }
                if let children = node.children, let member = lookup(children) { return member }
            }
            return nil
        }
        return lookup(rooms)
    }

    private func chatTarget(_ conversation: ChatConversation) -> ChatScope? {
        switch conversation {
        case .server:
            return .server
        case .room(let id):
            return id == currentRoomID ? .room(id: id) : nil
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
            if case .room(let id) = conversation, let room = room(id) { state.name(conversation, room.name) }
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
        guard !pokes.isEmpty else { return }
        if let id = enqueuePokes(pokes, foreground: ClientNotifications.applicationIsActive,
                                 now: .now, playCue: play) {
            ClientNotifications.post(.poke, connectionID: notificationConnectionID, pokeID: id)
        }
    }

    /// Return the background notification target even when a burst shares one sound.
    func enqueuePokes(_ pokes: [ClientPoke], foreground: Bool, now: ContinuousClock.Instant,
                      playCue: (RoomSound) -> Void) -> UUID? {
        let visible = pokes.filter { !contacts.isBlocked($0.senderUid) }
        guard let id = pokeInbox?.receive(visible, from: self, foreground: foreground) else { return nil }
        if lastPokeCue.map({ $0.duration(to: now) >= .seconds(2) }) ?? true {
            lastPokeCue = now
            playCue(.poke)
        }
        return foreground ? nil : id
    }

    // A poke carries a UID, but no client ID. Do not guess between simultaneous logins.
    func pokeRecipients(for senders: Set<String>) -> [String: RoomMember] {
        guard !reconnecting, chatAccount != nil, !senders.isEmpty else { return [:] }
        var recipients: [String: RoomMember] = [:]
        var ambiguous: Set<String> = []
        func collect(_ nodes: [RoomNode]) {
            for node in nodes {
                for member in node.room.memberDetails where !member.isSelf {
                    guard let uid = member.uid, !uid.isEmpty, uid != identityUID,
                          senders.contains(uid), !contacts.isBlocked(uid) else { continue }
                    if recipients.updateValue(member, forKey: uid) != nil { ambiguous.insert(uid) }
                }
                if let children = node.children { collect(children) }
            }
        }
        collect(rooms)
        for uid in ambiguous { recipients[uid] = nil }
        return recipients
    }

    func acknowledgeHostMessage(_ prompt: HostMessagePrompt, ignore: Bool) {
        guard hostMessagePrompt == prompt, generation == prompt.generation,
              !reconnecting, roomTreeServerKey == prompt.serverKey else { return }
        if ignore { HostMessagePreferences.ignore(prompt) }
        hostMessagePrompt = nil
    }

    func disconnect() {
        disconnect(sound: .disconnected)
    }

    private func disconnect(sound: SoundEvent) {
        resetPresenceRequest()
        if let diagnosticConnection {
            ClientDiagnostics.shared.record(.disconnected, connection: diagnosticConnection)
            self.diagnosticConnection = nil
        }
        if let session {
            receiveChat(session.takeChat(), notify: false)
        }
        if let voice = audio.voice { talkHistory.collect(from: voice, server: server, serverKey: roomTreeServerKey, finish: true) }
        chatAccount = nil
        chatObservation = nil
        chatReading = nil
        connectionIdentity = nil
        submittedIdentityUID = nil
        chat = ChatState()
        chatSending = nil
        chatErrors = [:]
        pokeInbox?.remove(connectionID: notificationConnectionID)
        lastPokeCue = nil
        pendingChatNavigation = nil
        pendingIntercomNavigation = nil
        intercomNotificationID = UUID()
        hostMessagePrompt = nil
        pendingInvitePrivilegeKey = nil
        invitePrivilegeKeyResult = nil
        #if os(macOS)
        updateWindowTitle("OpenTS")
        roomGroups = []
        #endif
        if !server.isEmpty && !reconnecting { audio.signalSound(sound) }
        audio.disconnect()
        memberVolume = MemberPlaybackVolume(serverKey: nil)
        joining = false
        joinError = nil
        changingSubscription = false
        subscriptionError = nil
        currentRoomID = nil
        observer?.cancel()
        observer = nil
        networkMonitor?.cancel()
        networkMonitor = nil
        session?.disconnect()
        session = nil
        active = false
        reconnecting = false
        server = ""
        roomTreeServerKey = nil
        rooms = []
    }
}

extension JoinFailure {
    var userMessage: String {
        switch self {
        case .permissionDenied(let permission):
            if let permission {
                return String(localized: "Your identity lacks permission to join this room (permission ID: \(String(permission))).")
            }
            return String(localized: "Your identity lacks permission to join this room.")
        case .serverRejected(let code, let reason):
            return String(localized: "The server declined the room change: \(reason) (error code: \(String(code))).")
        case .other(let message):
            return NSLocalizedString(message, comment: "Room error")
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
            return String(localized: "This room is no longer available.")
        case .other(let message):
            return NSLocalizedString(message, comment: "Room subscription error")
        }
    }
}
