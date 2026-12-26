import Foundation

/// Exercises the same published state the three server workspaces observe.
@main struct WorkspaceRecoveryCheck {
    static func checkManualTalk() {
        var talk = ManualTalkState()
        for source in [ManualTalkState.Source.button, .shortcut, .continuous] {
            talk.set(source, true, enabled: true)
            precondition(source == .continuous ? talk.continuous : talk.held)
            talk.suspend()
            precondition(!talk.held && !talk.continuous)
            talk.set(source, true, enabled: false) // queued press during reconnect
            precondition(!talk.held && !talk.continuous)
            talk.set(source, false, enabled: true) // old gesture ends on new route
            precondition(!talk.held && !talk.continuous)
        }
        talk.set(.shortcut, true, enabled: true)
        talk.releaseView()
        precondition(talk.held)
        talk.suspend()
        precondition(!talk.held)
    }

    @MainActor static func main() {
        checkManualTalk()
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              URL.applicationSupportDirectory.resolvingSymlinksInPath().path.hasPrefix(
                  URL(fileURLWithPath: home).resolvingSymlinksInPath().path + "/") else {
            fatalError("Run with scripts/check-ui-regressions.sh to isolate chat data")
        }
        #if os(macOS)
        var workspace = MacServerWorkspace()
        precondition(workspace.page == .rooms && !workspace.showsDetails)
        workspace.select(.chat)
        precondition(workspace.showsDetails)
        workspace.showsDetails = false
        workspace.select(.intercom)
        workspace.revealSelection(alongside: true)
        precondition(workspace.page == .intercom && workspace.showsDetails)
        workspace.select(.chat)
        workspace.select(.chat)
        precondition(workspace.page == .chat && !workspace.showsDetails)
        workspace.revealSelection(alongside: false)
        workspace.revealSelection(alongside: false)
        precondition(workspace.page == .rooms && workspace.returnPage == .chat)
        workspace.select(.intercom)
        precondition(workspace.returnPage == nil && workspace.showsDetails)
        #endif
        let suite = "OpenTS.WorkspaceRecoveryCheck.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ServerModel(roomTreeDefaults: defaults)
        let firstServer = "ts3:first:1"
        let secondServer = "ts3:second:1"
        let room = Room(id: 7, parent: 0, predecessor: 0, name: "Studio", iconId: 0, codec: "OpusVoice",
                        audioSupported: true, kind: "Permanent", members: [], memberDetails: [],
                        subscribed: true, passwordRequired: false, topic: nil, description: nil, capacity: nil, neededTalkPower: nil)
        let live = Snapshot(server: "Local test", serverKey: firstServer, reconnecting: false, audioGeneration: 1, rooms: [room],
                            roomGroups: [], currentRoom: room.id, peerIds: [], identityUid: "test", error: nil)
        let lost = Snapshot(server: "", serverKey: nil, reconnecting: true, audioGeneration: 2, rooms: [],
                            roomGroups: [], currentRoom: nil, peerIds: [], identityUid: "", error: nil)
        let scope = ChatConversation.room(id: room.id)
        let account = ChatAccount(server: firstServer, identity: live.identityUid)
        model.applySnapshot(live, previous: nil)
        precondition(model.roomTreeServerKey == firstServer)
        precondition(model.savedRoomExpansion(for: firstServer) == nil)
        var firstExpansion = model.savedRoomExpansion(for: firstServer) ?? RoomExpansion()
        precondition(firstExpansion.contains(room.id) && firstExpansion.contains(UInt64.max))
        firstExpansion.setOpen(false, for: room.id)
        precondition(!firstExpansion.contains(room.id) && firstExpansion.contains(42))
        firstExpansion.setOpen(true, for: room.id)
        precondition(firstExpansion == RoomExpansion())
        firstExpansion.setOpen(false, for: UInt64.max)
        defaults.set(Data("[7,42]".utf8), forKey: "roomTreeExpansion.v1.legacy")
        precondition(model.savedRoomExpansion(for: "legacy") == RoomExpansion(defaultOpen: false, exceptions: [7, 42]))
        defaults.set(Data("[]".utf8), forKey: "roomTreeExpansion.v1.legacy")
        precondition(model.savedRoomExpansion(for: "legacy") == RoomExpansion(defaultOpen: false))
        model.saveRoomExpansion(firstExpansion, for: firstServer)
        model.setChatDraft("Unsent draft", for: scope, account: account)
        model.applySnapshot(lost, previous: live)
        precondition(model.reconnecting && model.currentRoom == room && model.server == live.server)
        precondition(model.identityUID == live.identityUid && model.chat[scope].draft == "Unsent draft")
        precondition(model.roomTreeServerKey == firstServer)
        precondition(!model.retryInBackground)
        model.audio.press(true)
        #if os(macOS)
        model.audio.setShortcutHeld(true)
        #endif
        model.audio.setContinuousTransmission(true)
        precondition(!model.audio.roomTalking && !model.audio.continuousArmed)
        model.continueRetryInBackground()
        model.applySnapshot(lost, previous: lost)
        precondition(model.retryInBackground)
        var restored = live
        restored.audioGeneration = lost.audioGeneration
        model.applySnapshot(restored, previous: lost)
        precondition(!model.retryInBackground)
        precondition(!model.audio.roomTalking && !model.audio.continuousArmed)
        precondition(!model.reconnecting && model.currentRoom == room && model.chat[scope].draft == "Unsent draft")
        precondition(model.roomTreeServerKey == firstServer)
        precondition(model.savedRoomExpansion(for: firstServer) == firstExpansion)

        var sameName = restored
        sameName.serverKey = secondServer
        model.applySnapshot(sameName, previous: restored)
        precondition(model.server == live.server && model.roomTreeServerKey == secondServer)
        precondition(model.savedRoomExpansion(for: secondServer) == nil)
        precondition(model.chat[scope].draft == nil)
        model.setChatDraft("Stale write", for: scope, account: account)
        precondition(model.chat[scope].draft == nil)
        model.saveRoomExpansion(RoomExpansion(defaultOpen: false), for: secondServer)
        model.applySnapshot(restored, previous: sameName)
        precondition(model.chat[scope].draft == "Unsent draft")
        let reloaded = ServerModel(roomTreeDefaults: UserDefaults(suiteName: suite)!)
        precondition(reloaded.savedRoomExpansion(for: firstServer) == firstExpansion)
        var collapsed = reloaded.savedRoomExpansion(for: secondServer)!
        precondition(!collapsed.contains(room.id) && !collapsed.contains(42))
        collapsed.setOpen(true, for: room.id)
        precondition(collapsed.contains(room.id) && !collapsed.contains(42))
        model.disconnect()
        precondition(model.currentRoom == nil && model.rooms.isEmpty && model.chat.threads.isEmpty)
        precondition(model.roomTreeServerKey == nil)
        print("Retry retains the workspace, draft and server key. Room expansion survives reload and stays separate for same-name servers.")
    }
}
