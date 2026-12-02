import SwiftUI
#if os(macOS)
import AppKit
#endif

@main
struct OpenTSApp: App {
    @StateObject private var tabs = ServerTabs()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacApplicationDelegate.self) private var macDelegate
    @StateObject private var updater = AppUpdater()
    @AppStorage(ChannelTreeDensity.storageKey) private var channelTreeDensity = ChannelTreeDensity.standard
    #else
    @UIApplicationDelegateAdaptor(MobileNotificationDelegate.self) private var notifications
    #endif

    var body: some Scene {
        let tabs = tabsForLifecycle
        #if os(macOS)
        Window("OpenTS", id: "main") {
            openingInvites(ServerTabsView(tabs: tabs))
                .sheet(isPresented: $tabs.managingBookmarks) {
                    BookmarkManager(model: tabs.selected.model)
                }
        }
        .defaultSize(width: 820, height: 540)
        .handlesExternalEvents(matching: ServerInvite.schemes)
        .commands {
            CommandGroup(after: .appInfo) { UpdateMenuItem(updater: updater) }
            CommandGroup(after: .sidebar) {
                Toggle("Standard Channel Spacing", isOn: channelSpacingChoice(.standard))
                    .keyboardShortcut("=", modifiers: .command)
                Toggle("Compact Channel Spacing", isOn: channelSpacingChoice(.compact))
                    .keyboardShortcut("-", modifiers: .command)
            }
            CommandMenu(Text(MacMenuPriority.connections)) {
                Button("Connect…", action: tabs.requestConnection)
                    .keyboardShortcut("s", modifiers: .command)
                Button("Disconnect from Current") { tabs.disconnect(tabs.selected.model) }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(!tabs.selected.model.active)
                Button("Disconnect from All", action: tabs.disconnectAll)
                    .disabled(!tabs.hasActiveConnection)
            }
            BookmarkMenuCommands(tabs: tabs)
            ServerToolCommands(tabs: tabs)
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

    #if os(macOS)
    private func channelSpacingChoice(_ choice: ChannelTreeDensity) -> Binding<Bool> {
        Binding(get: { channelTreeDensity == choice }, set: { _ in channelTreeDensity = choice })
    }
    #endif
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
private final class MacApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var tabs: ServerTabs?
    private var waitingForConnections = false

    func applicationDidUpdate(_ notification: Notification) {
        guard let menu = (notification.object as? NSApplication)?.mainMenu else { return }
        MacMenuPriority.placeBusinessMenus(in: menu)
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

    @MainActor
    static func placeBusinessMenus(in menu: NSMenu) {
        // SwiftUI installs CommandMenu after View and can rebuild the menu as scenes change.
        // Move the existing items after the application menu to preserve their actions.
        let titles = [String(localized: connections), String(localized: bookmarks)]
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

private struct BookmarkMenuCommands: Commands {
    @ObservedObject var tabs: ServerTabs
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu(Text(MacMenuPriority.bookmarks)) {
            Button("Manage Bookmarks…") {
                openWindow(id: "main")
                tabs.managingBookmarks = true
            }
            Divider()
            BookmarkConnectionMenuItems(connect: tabs.connect(to:))
        }
    }
}

private struct ServerToolCommands: Commands {
    @ObservedObject var tabs: ServerTabs
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Tools") {
            Button("Group permissions", action: showPermissions)
                .disabled(tabs.selected.model.groupPermissionSession == nil)
            Button("Server log") { openWindow(id: ServerLogWindow.windowID) }
                .disabled(tabs.selected.model.connectedSession == nil)
            Button("Client diagnostics") { openWindow(id: ClientDiagnosticsView.windowID) }
        }
    }

    private func showPermissions() {
        guard tabs.requestPermissionDirectory() else { return }
        openWindow(id: PermissionDirectoryWindow.windowID)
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
