import SwiftUI
#if os(macOS)
import AppKit
import UserNotifications
#endif

@main
struct OpenTSApp: App {
    @StateObject private var tabs = ServerTabs()
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(MacApplicationDelegate.self) private var macDelegate
    @StateObject private var updater = AppUpdater()
    @AppStorage(RoomTreeDensity.storageKey) private var roomTreeDensity = RoomTreeDensity.standard
    #else
    @UIApplicationDelegateAdaptor(MobileNotificationDelegate.self) private var notifications
    #endif

    var body: some Scene {
        let tabs = tabsForLifecycle
        #if os(macOS)
        Window("OpenTS", id: "main") {
            openingInvites(ServerTabsView(tabs: tabs))
                .sheet(item: $tabs.macUtility) { utility in
                    switch utility {
                    case .bookmarks: BookmarkManager(model: tabs.selected.model)
                    case .contacts: LocalContactsView()
                    case .identities: IdentityImportView(selectedUID: Binding(
                        get: { tabs.selected.model.selectedIdentityUID },
                        set: { tabs.selected.model.selectedIdentityUID = $0 }
                    ))
                    }
                }
        }
        .defaultSize(width: 1000, height: 660)
        .handlesExternalEvents(matching: ServerInvite.schemes)
        .commands {
            CommandGroup(after: .appInfo) { UpdateMenuItem(updater: updater) }
            MacConnectionCommands(tabs: tabs, roomTreeDensity: $roomTreeDensity)
        }
        Settings { AppSettingsView(model: tabs.selected.model) }
        Window("Permissions", id: PermissionDirectoryWindow.windowID) {
            PermissionDirectoryWindow(tabs: tabs)
        }
        .defaultSize(width: 1080, height: 620)
        Window("Server log", id: ServerLogWindow.windowID) {
            ServerLogWindow(tabs: tabs)
        }
        .defaultSize(width: 760, height: 490)
        Window("Client diagnostics", id: ClientDiagnosticsView.windowID) {
            ClientDiagnosticsView()
        }
        .defaultSize(width: 580, height: 380)
        MenuBarExtra("OpenTS", systemImage: tabs.hasActiveConnection ? "waveform.circle.fill" : "waveform") {
            StatusMenu(tabs: tabs, model: tabs.selected.model, updater: updater)
        }
        #else
        WindowGroup {
            openingInvites(MobileServerTabsView(tabs: tabs))
                .onReceive(notifications.$openedChat.compactMap { $0 }, perform: tabs.openNotifiedChat)
        }
            .handlesExternalEvents(matching: ServerInvite.schemes)
        #endif
    }

    private var tabsForLifecycle: ServerTabs {
        #if os(macOS)
        macDelegate.tabs = tabs
        macDelegate.showMain = { [openWindow] in openWindow(id: "main") }
        #else
        notifications.tabs = tabs
        #endif
        return tabs
    }

    private func openingInvites(_ content: some View) -> some View {
        content
            .onOpenURL(perform: tabs.openInvite)
            .handlesExternalEvents(preferring: ServerInvite.schemes, allowing: ServerInvite.schemes)
            .alert("TeamSpeak invite link", isPresented: $tabs.invalidInvite) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("This TeamSpeak invite link is invalid.")
            }
    }


}

enum TerminationDisconnects {
    static func wait(for sessions: [Session], milliseconds: UInt32) {
        let deadline = ContinuousClock.now + .milliseconds(milliseconds)
        for session in sessions {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return }
            let parts = remaining.components
            let millis = parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
            _ = session.waitForDisconnect(timeoutMillis: UInt32(millis))
        }
    }
}

#if os(macOS)
@MainActor
private final class MacApplicationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var tabs: ServerTabs?
    var showMain: (() -> Void)?
    private var waitingForConnections = false
    private var menuUpdateScheduled = false

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                           withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        // Keep the notification completion on the main thread, as on iOS.
        Task { @MainActor in
            defer { completionHandler() }
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
            let info = response.notification.request.content.userInfo
            if let value = info[ClientNotifications.intercomKey] as? String, let id = UUID(uuidString: value),
               tabs?.openNotifiedIntercom(id) == true {
                showMain?()
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            guard let value = info[ClientNotifications.pokeKey] as? String,
                  let id = UUID(uuidString: value) else { return }
            tabs?.pokeInbox.present(id, highlight: true)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        for name in [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(menuItemsChanged(_:)),
                                                   name: name, object: nil)
        }
        scheduleMenuUpdate()
    }

    @objc private func menuItemsChanged(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu, menu === NSApp.mainMenu else { return }
        scheduleMenuUpdate()
    }

    func applicationDidUpdate(_ notification: Notification) {
        scheduleMenuUpdate()
    }

    private func scheduleMenuUpdate() {
        guard !menuUpdateScheduled else { return }
        menuUpdateScheduled = true
        // SwiftUI may insert system menus after updating the focused connection.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { self.menuUpdateScheduled = false }
            if let menu = NSApp.mainMenu { MacMenuPriority.placeBusinessMenus(in: menu) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if waitingForConnections { return .terminateLater }
        guard let sessions = tabs?.requestTerminationDisconnects(), !sessions.isEmpty else {
            return .terminateNow
        }
        waitingForConnections = true
        Task {
            await Task.detached {
                TerminationDisconnects.wait(for: sessions, milliseconds: 2_200)
            }.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private enum MacMenuPriority {
    static let connections: LocalizedStringResource = "Connections"
    static let bookmarks: LocalizedStringResource = "Bookmarks"
    static let me: LocalizedStringResource = "Me"
    static let server: LocalizedStringResource = "Server"
    static let tools: LocalizedStringResource = "Tools"

    @MainActor
    static func placeBusinessMenus(in menu: NSMenu) {
        // SwiftUI installs CommandMenu after View and can rebuild the menu as scenes change.
        // Move the existing items after the application menu to preserve their actions.
        let titles = [connections, bookmarks, me, server, tools].map { String(localized: $0) }
        let items = titles.compactMap { title in
            menu.items.first { $0.title == title || $0.submenu?.title == title }
        }
        guard items.count == titles.count else { return }
        for (offset, item) in items.enumerated() {
            let destination = offset + 1
            if menu.index(of: item) != destination {
                menu.removeItem(item)
                menu.insertItem(item, at: destination)
            }
        }
    }
}

private struct MacConnectionCommands: Commands {
    @ObservedObject var tabs: ServerTabs
    @Binding var roomTreeDensity: RoomTreeDensity
    @FocusedValue(\.macConnectionMenu) private var connectionMenu
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu(Text(MacMenuPriority.connections)) {
            Button("Connect…", action: tabs.requestConnection)
                .keyboardShortcut("s", modifiers: .command)
            Button("Disconnect from Current") { tabs.disconnect(tabs.selected.model) }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(!tabs.selected.model.active)
            Button("Disconnect from All", action: tabs.disconnectAll)
                .disabled(!tabs.hasActiveConnection)
        }
        CommandMenu(Text(MacMenuPriority.bookmarks)) {
            Button("Manage Bookmarks…") { showUtility(.bookmarks) }
            connectionAction("Save current connection as bookmark", .saveBookmark)
            Divider()
            BookmarkConnectionMenuItems(connect: tabs.connect(to:))
        }
        CommandMenu(Text(MacMenuPriority.me)) {
            connectionAction("Change Nickname", .changeNickname)
            Button("My Identity") { performLocal(.myIdentity, fallback: .identities) }
            Divider()
            connectionAction(connectionMenu?.hasTalkPowerRequest == true ?
                             "Cancel Talk Power Request" : "Request Talk Power", .talkPower)
        }
        CommandMenu(Text(MacMenuPriority.server)) {
            connectionAction("Server Properties", .serverProperties)
            connectionAction("Server Members", .serverMembers)
            connectionAction("Temporary Server Passwords", .temporaryPasswords)
            Divider()
            connectionAction("Use Privilege Key", .usePrivilegeKey)
            connectionAction("Manage Privilege Keys", .managePrivilegeKeys)
            connectionAction("Server Complaints", .serverComplaints)
            Divider()
            connectionAction("Copy server invite link", .copyServerInvite)
        }
        CommandMenu(Text(MacMenuPriority.tools)) {
            Button("Local contacts") { performLocal(.localContacts, fallback: .contacts) }
            connectionAction("Offline Messages", .offlineMessages)
            Divider()
            Button("Group permissions", action: showPermissions)
                .disabled(tabs.selected.model.groupPermissionSession == nil)
            Toggle("Server Log Sidebar", isOn: $tabs.showsServerLog)
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(tabs.selected.model.connectedSession == nil)
            Button("Server log") { openWindow(id: ServerLogWindow.windowID) }
                .disabled(tabs.selected.model.connectedSession == nil)
            Button("Client diagnostics") { openWindow(id: ClientDiagnosticsView.windowID) }
        }
        CommandGroup(after: .sidebar) {
            connectionAction("Toggle Sidebar", .toggleSidebar)
                .keyboardShortcut("s", modifiers: [.command, .control])
            connectionAction("Find rooms or members", .findRoom)
                .keyboardShortcut("f", modifiers: .command)
            connectionAction("Show current room", .showCurrentRoom)
                .keyboardShortcut("l", modifiers: .command)
            Divider()
            connectionAction("Rooms", .showOverview)
                .keyboardShortcut("1", modifiers: .command)
            connectionAction("Text chat", .toggleChat)
                .keyboardShortcut("2", modifiers: .command)
            connectionAction("Intercom", .toggleTalkGroupPanel)
                .keyboardShortcut("3", modifiers: .command)
            Divider()
            Toggle("Standard Room Spacing", isOn: roomSpacingChoice(.standard))
                .keyboardShortcut("=", modifiers: .command)
            Toggle("Compact Room Spacing", isOn: roomSpacingChoice(.compact))
                .keyboardShortcut("-", modifiers: .command)
        }
    }

    private func connectionAction(_ title: LocalizedStringKey, _ action: MacConnectionMenu.Action) -> some View {
        Button(title) { connectionMenu?.perform(action) }
            .disabled(connectionMenu?.canPerform(action) != true)
    }

    private func performLocal(_ action: MacConnectionMenu.Action, fallback: ServerTabs.MacUtility) {
        if let connectionMenu, connectionMenu.canPerform(action) {
            connectionMenu.perform(action)
        } else {
            showUtility(fallback)
        }
    }

    private func showUtility(_ utility: ServerTabs.MacUtility) {
        openWindow(id: "main")
        tabs.macUtility = utility
    }

    private func showPermissions() {
        guard tabs.requestPermissionDirectory() else { return }
        openWindow(id: PermissionDirectoryWindow.windowID)
    }

    private func roomSpacingChoice(_ choice: RoomTreeDensity) -> Binding<Bool> {
        Binding(get: { roomTreeDensity == choice }, set: { _ in roomTreeDensity = choice })
    }
}

private struct StatusMenu: View {
    @ObservedObject var tabs: ServerTabs
    @ObservedObject var model: ServerModel
    @ObservedObject var updater: AppUpdater
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.reconnecting { Text("Reconnecting…") }
        else if model.active { if model.server.isEmpty { Text("Connecting…") } else { Text(verbatim: model.server) } }
        Button("Show OpenTS", action: showWindow)
        Button("Connect…") {
            tabs.requestConnection()
            showWindow()
        }
        Button("Disconnect") { tabs.disconnect(model) }
            .disabled(!model.active)
        Divider()
        VoiceMenu(audio: model.audio).disabled(model.server.isEmpty || model.reconnecting)
        Divider()
        UpdateMenuItem(updater: updater)
        Button("Quit OpenTS") { tabs.disconnectAll(); NSApp.terminate(nil) }
    }

    private func showWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif
