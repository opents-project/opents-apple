#if os(iOS)
import SwiftUI

struct MobileServerTabsView: View {
    @ObservedObject var tabs: ServerTabs

    var body: some View {
        ZStack {
            ForEach(tabs.entries) { tab in
                let selected = tab.id == tabs.selected.id
                ServerView(model: tab.model, tabSelected: selected, mobileTabs: tabs)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(selected ? 1 : 0)
                    .allowsHitTesting(selected)
                    .disabled(!selected)
                    .accessibilityHidden(!selected)
                    .zIndex(selected ? 1 : 0)
            }
        }
        .serverConnectionPresentation(tabs)
    }
}

extension View {
    @ViewBuilder func mobileConnectionsSidebarWidth(in windowWidth: CGFloat, widePhoneWidth: CGFloat? = nil) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            navigationSplitViewColumnWidth(min(440, max(245, (windowWidth * 0.45).rounded())))
        } else {
            navigationSplitViewColumnWidth(min: widePhoneWidth.map { $0 * 0.55 } ?? 170,
                                           ideal: widePhoneWidth.map { $0 * 0.565 } ?? 245,
                                           max: widePhoneWidth.map { $0 * 0.58 } ?? 440)
        }
    }

    @ViewBuilder func mobileAxisToolbar<Items: ToolbarContent>(
        @ToolbarContentBuilder items: @escaping (Bool) -> Items
    ) -> some View {
        if #available(iOS 27.1, *) {
            modifier(MobileAxisToolbar(items: items))
        } else {
            toolbar { items(false) }
        }
    }

    @ViewBuilder
    func mobileServerConnectionToolbar(tabs: ServerTabs?, navigationTitle: String = "",
                                       subtitle: String? = nil,
                                       alignsLeading: Bool = false) -> some View {
        if let tabs {
            if #available(iOS 27.1, *) {
                modifier(AdaptiveConnectionToolbar(tabs: tabs, title: navigationTitle, subtitle: subtitle,
                                                   alignsLeading: alignsLeading))
            } else {
                self.navigationTitle(navigationTitle).toolbar {
                    mobileConnectionTitle(tabs: tabs, subtitle: subtitle, alignsLeading: alignsLeading)
                }
            }
        } else {
            self.navigationTitle(navigationTitle)
        }
    }
}

@available(iOS 27.1, *)
private struct MobileAxisToolbar<Items: ToolbarContent>: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var verticalEdge
    let items: (Bool) -> Items

    func body(content: Content) -> some View {
        content.toolbar { items(verticalEdge != nil) }
    }
}

@ToolbarContentBuilder
private func mobileConnectionTitle(tabs: ServerTabs, subtitle: String?,
                                   alignsLeading: Bool) -> some ToolbarContent {
    if alignsLeading, #available(iOS 26.0, *) {
        ToolbarItem(placement: .topBarLeading) {
            MobileServerConnectionMenu(tabs: tabs, subtitle: subtitle)
        }
        .sharedBackgroundVisibility(.hidden)
    } else {
        ToolbarItem(placement: alignsLeading ? .topBarLeading : .principal) {
            MobileServerConnectionMenu(tabs: tabs, subtitle: subtitle)
        }
    }
}

@available(iOS 27.1, *)
private struct AdaptiveConnectionToolbar: ViewModifier {
    let tabs: ServerTabs
    let title: String
    let subtitle: String?
    let alignsLeading: Bool
    @Environment(\.toolbarVerticalEdge) private var verticalEdge

    func body(content: Content) -> some View {
        if verticalEdge != nil {
            content.navigationTitle("")
                .toolbar {
                    ToolbarItem(placement: .topBarPinnedTrailing) {
                        MobileServerConnectionMenu(tabs: tabs, iconOnly: true)
                    }
                    .axisBehavior(.verticalPreferred)
                }
        } else {
            content.navigationTitle(title).toolbar {
                mobileConnectionTitle(tabs: tabs, subtitle: subtitle, alignsLeading: alignsLeading)
            }
        }
    }
}

struct MobileServerConnectionMenu: View {
    @ObservedObject var tabs: ServerTabs
    var subtitle: String? = nil
    var iconOnly = false

    var body: some View {
        let selected = tabs.selected
        let title = tabs.label(for: selected).title
        Menu {
            if tabs.entries.count > 1 {
                Section("Connections") {
                    ForEach(tabs.entries) { tab in
                        let label = tabs.label(for: tab)
                        Button {
                            tabs.select(tab)
                        } label: {
                            Label {
                                let title = Text(verbatim: label.subtitle.map { "\(label.title) · \($0)" } ?? label.title)
                                let count = tab.model.unreadChatCount
                                count > 0 ? Text("\(title) (\(count))") : title
                            } icon: {
                                Image(systemName: tab.id == selected.id ? "checkmark" : "server.rack")
                            }
                        }
                    }
                }
            }
            Section {
                Button("New Connection", systemImage: "plus") { tabs.requestConnection() }
                Button("Disconnect from Current", systemImage: "bolt.horizontal.circle") {
                    tabs.disconnect(selected.model)
                }
                .disabled(!selected.model.active)
                if tabs.entries.count > 1 {
                    Button("Disconnect from All", systemImage: "bolt.slash") { tabs.disconnectAll() }
                        .disabled(!tabs.hasActiveConnection)
                }
            } header: {
                Text("Connections")
            }
        } label: {
            if iconOnly {
                Label("Connections", systemImage: "server.rack")
                    .accessibilityValue(Text(verbatim: title))
            } else {
                HStack(spacing: 5) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Connections").font(.headline)
                        Text(verbatim: subtitle.flatMap { $0 == title ? nil : "\(title) · \($0)" } ?? title)
                            .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
            }
        }
        .accessibilityHint("Connections")
    }
}

struct MobileServerConnectionsSection: View {
    @ObservedObject var tabs: ServerTabs

    var body: some View {
        Section {
            ForEach(tabs.entries) { tab in
                connectionRow(tab)
            }
        } header: {
            HStack {
                Text("Connections")
                Spacer()
                Button("New Connection", systemImage: "plus") {
                    tabs.requestConnection()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
        }
    }

    private func connectionRow(_ tab: ServerTabs.Tab) -> some View {
        let label = tabs.label(for: tab)
        let selected = tabs.selected.id == tab.id
        let model = tab.model
        let subtitle = label.subtitle ?? model.currentRoom?.name
        return HStack(spacing: 2) {
            Button {
                tabs.select(tab)
            } label: {
                HStack(spacing: 8) {
                    Group {
                        if model.reconnecting || (model.active && model.server.isEmpty) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "server.rack")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        }
                    }
                    .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: label.title).fontWeight(selected ? .semibold : .regular)
                        if let subtitle {
                            Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if model.unreadChat {
                        Text(model.unreadChatCount.formatted()).font(.caption.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel("\(model.unreadChatCount) unread messages")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(Text(model.reconnecting ? "Reconnecting…" : model.active ? "Connected" : "Disconnected"))
            MobileConnectionAudioActions(audio: model.audio,
                                         connectionName: subtitle.map { "\(label.title) · \($0)" } ?? label.title,
                                         reconnecting: model.reconnecting)
        }
        .frame(minHeight: 48)
        .padding(.horizontal, 8)
        .listRowBackground(Capsule().fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
            .padding(.vertical, 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .selectionDisabled()
        .contextMenu {
            Button("Disconnect", systemImage: "bolt.horizontal.circle") { tabs.disconnect(model) }
                .disabled(!model.active)
        }
    }
}

private struct MobileConnectionAudioActions: View {
    @ObservedObject var audio: VoiceAudio
    let connectionName: String
    let reconnecting: Bool

    var body: some View {
        let available = audio.voice != nil && !reconnecting
        let microphone = audio.microphoneEnabledForTab
        let output = audio.outputEnabledForTab
        Button {
            Task { await audio.setMicrophone(!microphone) }
        } label: {
            Image(systemName: available ? (microphone ? "mic.fill" : "mic.slash.fill") : "mic.badge.xmark")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(available ? (microphone ? Color.accentColor : Color.secondary) : Color.secondary.opacity(0.55))
        .accessibilityLabel(available ? Text(microphone ? "Mute Microphone" : "Enable Microphone") : Text("Microphone unavailable"))
        .accessibilityHint(Text("Connection: \(connectionName)"))
        .disabled(!available)

        Button(action: audio.toggleOutput) {
            Image(systemName: available ? (output ? "speaker.wave.2.fill" : "speaker.slash.fill") : "speaker.slash")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(available ? (output ? Color.accentColor : Color.secondary) : Color.secondary.opacity(0.55))
        .accessibilityLabel(available ? Text(output ? "Mute Output" : "Enable Output") : Text("Output unavailable"))
        .accessibilityHint(Text("Connection: \(connectionName)"))
        .disabled(!available)
    }
}
#endif
