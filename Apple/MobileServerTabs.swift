#if os(iOS)
import SwiftUI
import UIKit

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

struct MobileConnectionLayout {
    let width: CGFloat
    let isWidePhone: Bool
    let isTiled: Bool
    let navigationWidthClass: UserInterfaceSizeClass?

    @MainActor
    init(width: CGFloat, horizontal: UserInterfaceSizeClass?, vertical: UserInterfaceSizeClass?) {
        self.width = width
        let device = UIDevice.current.userInterfaceIdiom
        isWidePhone = device == .phone && horizontal == .regular && vertical == .regular && width >= 600
        isTiled = horizontal == .regular && (device == .pad || isWidePhone)
        navigationWidthClass = device == .phone && !isWidePhone ? .compact : horizontal
    }
}

struct MobileConnectionSplit<Sidebar: View, Detail: View>: View {
    let layout: MobileConnectionLayout
    var compactColumn: Binding<NavigationSplitViewColumn> = .constant(.detail)
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail
    @State private var compactVisibility = NavigationSplitViewVisibility.all

    @ViewBuilder
    var body: some View {
        if layout.isTiled {
            TiledConnectionSplit(layout: layout, sidebar: sidebar, detail: detail)
        } else {
            NavigationSplitView(columnVisibility: $compactVisibility, preferredCompactColumn: compactColumn) {
                sidebar().navigationSplitViewColumnWidth(min: 170, ideal: 245, max: 440)
            } detail: {
                detail()
            }
            .navigationSplitViewStyle(.balanced)
            .environment(\.horizontalSizeClass, layout.navigationWidthClass)
        }
    }
}

extension View {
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
        if let tabs, tabs.showsConnectionSwitcher {
            if #available(iOS 27.1, *) {
                modifier(AdaptiveConnectionToolbar(tabs: tabs, title: navigationTitle, subtitle: subtitle,
                                                   alignsLeading: alignsLeading))
            } else {
                self.navigationTitle(navigationTitle).toolbar {
                    mobileConnectionTitle(tabs: tabs, subtitle: subtitle, alignsLeading: alignsLeading)
                }
            }
        } else {
            self.navigationTitle(navigationTitle).mobileAxisToolbar { _ in
                if let tabs {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New Connection", systemImage: "plus", action: tabs.requestConnection)
                            .labelStyle(.iconOnly)
                            .accessibilityIdentifier("mobile-toolbar-new-connection")
                    }
                }
            }
        }
    }
}

private struct TiledConnectionSplit<Sidebar: View, Detail: View>: View {
    let layout: MobileConnectionLayout
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail
    @AppStorage("mobileConnectionsSidebarFraction") private var savedFraction = 0.0
    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState private var dragOffset: CGFloat = 0

    private var naturalWidth: CGFloat {
        layout.isWidePhone ? layout.width * 0.565 : min(440, max(245, layout.width * 0.45))
    }

    private var preferred: CGFloat {
        clamped(savedFraction > 0 ? layout.width * savedFraction : naturalWidth)
    }

    var body: some View {
        let width = clamped(preferred + dragOffset)
        HStack(spacing: 0) {
            NavigationStack {
                sidebar()
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .toolbar(.hidden, for: .navigationBar)
            }
            .frame(width: width)
            .background(.background)
            Divider()
            NavigationStack { detail() }
                .frame(maxWidth: .infinity)
        }
        .overlay(alignment: .leading) {
            resizeHandle(width: width)
                .padding(.leading, max(0, width - 14))
        }
    }

    private func resizeHandle(width: CGFloat) -> some View {
        let proportion = Double(width / max(1, layout.width))
        return Capsule()
            .fill(.secondary.opacity(0.45))
            .frame(width: 3, height: 32)
            .frame(width: 28, height: 64)
            .contentShape(Rectangle())
            .accessibilityLabel("Sidebar width")
            .accessibilityValue(Text(proportion.formatted(.percent.precision(.fractionLength(0)))))
            .accessibilityIdentifier("mobile-connections-divider")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: save(width + 32)
                case .decrement: save(width - 32)
                @unknown default: break
                }
            }
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($dragOffset) { value, offset, _ in offset = horizontalOffset(value) }
                .onEnded { value in save(preferred + horizontalOffset(value)) })
    }

    private func clamped(_ width: CGFloat) -> CGFloat {
        let minimum = min(224, layout.width * 0.4)
        let detailMinimum: CGFloat = layout.isWidePhone ? 290 : 320
        let maximum = max(minimum, min(560, layout.width - detailMinimum))
        return min(maximum, max(minimum, width))
    }

    private func save(_ width: CGFloat) {
        savedFraction = clamped(width) / max(1, layout.width)
    }

    private func horizontalOffset(_ value: DragGesture.Value) -> CGFloat {
        layoutDirection == .rightToLeft ? -value.translation.width : value.translation.width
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
        let pending = tabs.isPendingConnection(selected.model)
        Menu {
            if tabs.showsConnectionSwitcher {
                Section("Connections") {
                    ForEach(tabs.entries) { tab in
                        Button {
                            tabs.select(tab)
                        } label: {
                            Label {
                                let title = Text(verbatim: connectionTitle(tab))
                                let count = tab.model.unreadChatCount
                                count > 0 ? Text("\(title) (\(count))") : title
                            } icon: {
                                Image(systemName: tab.id == selected.id ? "checkmark" : "server.rack")
                            }
                        }
                    }
                }
                let withAudio = tabs.entries.filter { $0.model.audio.voice != nil && !$0.model.reconnecting }
                if !withAudio.isEmpty {
                    Menu("Audio", systemImage: "slider.horizontal.3") {
                        ForEach(withAudio) { tab in
                            Menu {
                                ConnectionAudioActions(audio: tab.model.audio, inMenu: true)
                            } label: {
                                Text(verbatim: connectionTitle(tab))
                            }
                        }
                    }
                }
            }
            Section {
                Button("New Connection", systemImage: "plus") { tabs.requestConnection() }
                Button(pending ? "Cancel Connection" : "Disconnect from Current",
                       systemImage: "bolt.horizontal.circle", role: pending ? nil : .destructive) {
                    tabs.disconnect(selected.model)
                }
                .disabled(!selected.model.active && !pending)
                if tabs.showsConnectionSwitcher {
                    Button("Disconnect from All", systemImage: "bolt.slash", role: .destructive) { tabs.disconnectAll() }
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
        .accessibilityIdentifier("mobile-connection-switcher")
    }

    private func connectionTitle(_ tab: ServerTabs.Tab) -> String {
        let label = tabs.label(for: tab)
        return label.subtitle.map { "\(label.title) · \($0)" } ?? label.title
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
            MobileConnectionsHeader(newConnection: tabs.requestConnection)
        }
        .listSectionSeparator(.hidden)
    }

    private func connectionRow(_ tab: ServerTabs.Tab) -> some View {
        let label = tabs.label(for: tab)
        let selected = tabs.selected.id == tab.id
        let model = tab.model
        let pending = tabs.isPendingConnection(model)
        let status = connectionStatus(model, pending: pending)
        let subtitle = label.subtitle ?? model.currentRoom?.name
        return HStack(spacing: 2) {
            Button {
                tabs.select(tab)
            } label: {
                HStack(spacing: 8) {
                    Group {
                        if model.reconnecting || (pending && model.error == nil) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: model.error == nil ? "server.rack" : "exclamationmark.circle")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        }
                    }
                    .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: label.title).fontWeight(selected ? .semibold : .regular)
                        if let subtitle {
                            Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary)
                        } else if pending {
                            Text(status).font(.caption).foregroundStyle(.secondary)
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
            .accessibilityValue(Text(status))
            ConnectionAudioActions(audio: model.audio,
                                   connectionName: subtitle.map { "\(label.title) · \($0)" } ?? label.title,
                                   reconnecting: model.reconnecting)
            Menu {
                let title: LocalizedStringKey = pending || model.reconnecting ? "Cancel Connection" : "Disconnect"
                Button(title, systemImage: "rectangle.portrait.and.arrow.right",
                       role: model.reconnecting ? nil : .destructive) { tabs.disconnect(model) }
            } label: {
                Label("Connection options", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(!model.active && !pending)
        }
        .frame(minHeight: 48)
        .padding(.horizontal, 8)
        .listRowBackground(Capsule().fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
            .padding(.vertical, 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .selectionDisabled()
        .listRowSeparator(.hidden)
    }

    private func connectionStatus(_ model: ServerModel, pending: Bool) -> LocalizedStringKey {
        if model.error != nil { return "Connection failed" }
        if pending { return "Connecting…" }
        if model.reconnecting { return "Reconnecting…" }
        return model.active ? "Connected" : "Disconnected"
    }
}

struct MobileConnectionsHeader: View {
    let newConnection: () -> Void

    var body: some View {
        HStack {
            Text("Connections").foregroundStyle(.secondary)
            Spacer()
            Button("New Connection", systemImage: "plus", action: newConnection)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("mobile-sidebar-new-connection")
        }
    }
}
#endif
