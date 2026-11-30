import SwiftUI

@main
struct OpenTSApp: App {
    @StateObject private var tabs = ServerTabs()
    #if os(macOS)
    @StateObject private var updater = AppUpdater()
    @AppStorage(ChannelTreeDensity.storageKey) private var channelTreeDensity = ChannelTreeDensity.standard
    @AppStorage(ServerBookmark.storageKey) private var bookmarkData = Data()
    @AppStorage(BookmarkFolders.storageKey) private var bookmarkFolderData = Data()
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("OpenTS", id: "main") {
            openingInvites(ServerTabsView(tabs: tabs))
                .alert("Bookmark", isPresented: Binding(
                    get: { tabs.bookmarkConnectionError != nil },
                    set: { if !$0 { tabs.bookmarkConnectionError = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(verbatim: tabs.bookmarkConnectionError ?? "")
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
            CommandMenu("Connections") {
                Button("Connect…") { tabs.requestConnection(forceNewTab: tabs.hasActiveConnection) }
                    .keyboardShortcut("s", modifiers: .command)
                Button("Disconnect from Current") { tabs.disconnect(tabs.selected.model) }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(!tabs.selected.model.active)
                Button("Disconnect from All", action: tabs.disconnectAll)
                    .disabled(!tabs.hasActiveConnection)
            }
            CommandMenu("Bookmarks") {
                let bookmarks = ServerBookmark.saved(from: bookmarkData)
                let folders = BookmarkFolders.saved(from: bookmarkFolderData)
                let grouped = folders.groupedBookmarks(bookmarks)
                if bookmarks.isEmpty && folders.entries.isEmpty { Button("No Bookmarks") {}.disabled(true) }
                bookmarkCommands(grouped[nil, default: []])
                ForEach(folders.entries) { folder in
                    Menu {
                        let members = grouped[folder.id, default: []]
                        if members.isEmpty { Button("No Bookmarks") {}.disabled(true) }
                        bookmarkCommands(members)
                    } label: {
                        Text(verbatim: folder.name)
                    }
                }
            }
            ServerToolCommands(tabs: tabs)
        }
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
        WindowGroup { openingInvites(MobileServerTabsView(tabs: tabs)) }
            .handlesExternalEvents(matching: ServerInvite.schemes)
        #endif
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

    private func bookmarkCommands(_ bookmarks: [ServerBookmark]) -> some View {
        ForEach(bookmarks) { bookmark in
            Button { tabs.connect(to: bookmark) } label: { Text(verbatim: bookmark.name) }
        }
    }
    #endif
}

#if os(macOS)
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
            tabs.requestConnection(forceNewTab: tabs.hasActiveConnection)
            showWindow()
        }
        Button(model.active && model.server.isEmpty ? "Cancel Connection" : "Disconnect") { tabs.disconnect(model) }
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
