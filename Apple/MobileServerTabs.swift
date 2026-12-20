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
    var detailOnly = false
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail
    @State private var compactVisibility = NavigationSplitViewVisibility.all

    @ViewBuilder
    var body: some View {
        if layout.isTiled {
            TiledConnectionSplit(layout: layout, detailOnly: detailOnly, sidebar: sidebar, detail: detail)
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
    func mobileServerConnectionToolbar(tabs: ServerTabs?, navigationTitle: String, titleLimit: CGFloat) -> some View {
        if let tabs {
            if #available(iOS 27.1, *) {
                modifier(AdaptiveConnectionToolbar(tabs: tabs, titleLimit: titleLimit))
            } else {
                self.navigationTitle("").toolbar { mobileConnectionTitle(tabs: tabs, titleLimit: titleLimit) }
            }
        } else {
            self.navigationTitle(navigationTitle)
        }
    }
}

private struct TiledConnectionSplit<Sidebar: View, Detail: View>: View {
    let layout: MobileConnectionLayout
    let detailOnly: Bool
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail
    @AppStorage("mobileConnectionsSidebarFraction") private var savedFraction = 0.0
    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState private var dragOffset: CGFloat = 0

    private var naturalWidth: CGFloat {
        // Leave space for a 390 pt conversation and a 328 pt inspector when possible.
        layout.isWidePhone ? layout.width * 0.565 : min(340, max(245, layout.width * 0.29))
    }

    private var preferred: CGFloat {
        clamped(savedFraction > 0 ? layout.width * savedFraction : naturalWidth)
    }

    var body: some View {
        let width = clamped(preferred + dragOffset)
        HStack(spacing: 0) {
            if !detailOnly {
                NavigationStack {
                    sidebar()
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        // Keep iPad window controls in the system navigation bar,
                        // above the first interactive row in each sidebar.
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar(layout.isWidePhone ? .hidden : .visible, for: .navigationBar)
                }
                .frame(width: width)
                .background(.background)
                Divider()
            }
            NavigationStack { detail() }
                .frame(maxWidth: .infinity)
        }
        .overlay(alignment: .leading) {
            if !detailOnly {
                resizeHandle(width: width)
                    .padding(.leading, max(0, width - 14))
            }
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

@available(iOS 27.1, *)
private struct AdaptiveConnectionToolbar: ViewModifier {
    let tabs: ServerTabs
    let titleLimit: CGFloat
    @Environment(\.toolbarVerticalEdge) private var verticalEdge

    func body(content: Content) -> some View {
        content.navigationTitle("")
            .toolbar {
                if verticalEdge != nil {
                    ToolbarItem(placement: .topBarPinnedTrailing) {
                        MobileServerConnectionMenu(tabs: tabs, iconOnly: true)
                    }
                    .axisBehavior(.verticalPreferred)
                } else {
                    mobileConnectionTitle(tabs: tabs, titleLimit: titleLimit)
                }
            }
    }
}

@ToolbarContentBuilder
private func mobileConnectionTitle(tabs: ServerTabs, titleLimit: CGFloat) -> some ToolbarContent {
    if #available(iOS 27.0, *), UIDevice.current.userInterfaceIdiom == .phone {
        ToolbarItem(placement: .topBarLeading) { MobileServerConnectionMenu(tabs: tabs, titleLimit: titleLimit) }
            .sharedBackgroundVisibility(.hidden)
            .visibilityPriority(.high)
    } else if #available(iOS 26.0, *) {
        ToolbarItem(placement: .topBarLeading) { MobileServerConnectionMenu(tabs: tabs, titleLimit: titleLimit) }
            .sharedBackgroundVisibility(.hidden)
    } else {
        ToolbarItem(placement: .topBarLeading) { MobileServerConnectionMenu(tabs: tabs, titleLimit: titleLimit) }
    }
}

struct MobileServerConnectionMenu: View {
    @ObservedObject var tabs: ServerTabs
    var iconOnly = false
    var titleLimit: CGFloat = 176
    var body: some View {
        let label = tabs.label(for: tabs.selected)
        let model = tabs.selected.model
        let room = model.currentRoom?.name
        let subtitle = tabs.showsConnectionSwitcher
            ? (label.subtitle ?? [room, model.nickname].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
            : nil
        ConnectionMenuButton(title: label.title, subtitle: subtitle, iconOnly: iconOnly, menu: connectionMenu)
            .frame(width: iconOnly ? 44 : min(titleLimit, ConnectionMenuButton.width(for: label.title, subtitle: subtitle)), height: 44)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var connectionMenu: UIMenu {
        let selected = tabs.selected
        let multiple = tabs.showsConnectionSwitcher
        var items: [UIMenuElement] = []
        if multiple {
            let connections = tabs.entries.map { tab in
                let label = tabs.label(for: tab)
                let action = UIAction(title: label.title, state: tab.id == selected.id ? .on : .off) { _ in
                    tabs.select(tab)
                }
                let room = label.subtitle ?? tab.model.currentRoom?.name
                if tab.model.unreadChat {
                    let unread = String(localized: "Unread Messages")
                    action.subtitle = [room, "\(unread) · \(tab.model.unreadChatCount.formatted())"]
                        .compactMap { $0 }.joined(separator: " · ")
                } else {
                    action.subtitle = room
                }
                return action
            }
            items.append(UIMenu(options: .displayInline, children: connections))
        }

        let create = UIAction(title: String(localized: "New Connection"), image: UIImage(systemName: "plus"),
                              attributes: tabs.connection == nil ? [] : .disabled) { _ in
            tabs.requestConnection()
        }
        let disconnectTitle = multiple ? String(localized: "Disconnect from Current") : String(localized: "Disconnect")
        let disconnect = UIAction(title: disconnectTitle, image: UIImage(systemName: "bolt.horizontal.circle"),
                                  attributes: selected.model.active ? .destructive : [.destructive, .disabled]) { _ in
            tabs.disconnect(selected.model)
        }
        var actions = [create, disconnect]
        if multiple && UIDevice.current.userInterfaceIdiom != .phone {
            actions.append(UIAction(title: String(localized: "Disconnect from All"), image: UIImage(systemName: "bolt.slash"),
                                    attributes: tabs.hasActiveConnection ? .destructive : [.destructive, .disabled]) { _ in
                tabs.disconnectAll()
            })
        }
        items.append(UIMenu(options: .displayInline, children: actions))
        return UIMenu(children: items)
    }
}

private struct ConnectionMenuButton: UIViewRepresentable {
    let title: String
    let subtitle: String?
    let iconOnly: Bool
    let menu: UIMenu

    // Respect the toolbar's proposed width so UIKit truncates long server names
    // inside the button instead of drawing over the back button.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: 44)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityIdentifier = "mobile-connection-switcher"
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        var configuration = UIButton.Configuration.plain()
        configuration.contentInsets = .zero
        if iconOnly {
            configuration.image = UIImage(systemName: "server.rack")
        } else {
            if let subtitle {
                configuration.subtitle = subtitle
                configuration.subtitleLineBreakMode = .byTruncatingMiddle
                configuration.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var attributes = incoming
                    attributes.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
                        for: .systemFont(ofSize: 12), maximumPointSize: 15)
                    attributes.foregroundColor = .secondaryLabel
                    return attributes
                }
            }
            configuration.title = title
            configuration.titleLineBreakMode = .byTruncatingTail
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var attributes = incoming
                attributes.font = UIFontMetrics(forTextStyle: .headline).scaledFont(
                    for: .systemFont(ofSize: 17, weight: .semibold), maximumPointSize: 21)
                return attributes
            }
            configuration.image = UIImage(systemName: "chevron.down",
                                          withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small))
            configuration.imagePlacement = .trailing
            configuration.imagePadding = 5
            configuration.baseForegroundColor = .label
        }
        button.contentHorizontalAlignment = iconOnly ? .center : .leading
        button.configuration = configuration
        button.accessibilityLabel = iconOnly ? String(localized: "Connections") : title
        button.accessibilityValue = iconOnly ? [title, subtitle].compactMap { $0 }.joined(separator: ", ") : subtitle
        button.accessibilityHint = iconOnly ? nil : String(localized: "Connections")
        button.menu = menu
    }

    static func width(for title: String, subtitle: String?) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .headline)
        let textWidth = (title as NSString).size(withAttributes: [.font: font]).width
        let subtitleWidth = ((subtitle ?? "") as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .caption1)]).width
        return min(176, max(88, ceil(max(textWidth, subtitleWidth)) + 20))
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
            Text("Connections").foregroundStyle(.secondary)
        }
        .listSectionSeparator(.hidden)
    }

    private func connectionRow(_ tab: ServerTabs.Tab) -> some View {
        let label = tabs.label(for: tab)
        let selected = tabs.selected.id == tab.id
        let model = tab.model
        let status = connectionStatus(model)
        let subtitle = label.subtitle ?? model.currentRoom?.name
        return HStack(spacing: 2) {
            Button {
                tabs.select(tab)
            } label: {
                HStack(spacing: 8) {
                    Group {
                        if model.reconnecting {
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
            Menu {
                Button("Disconnect", systemImage: "rectangle.portrait.and.arrow.right",
                       role: .destructive) { tabs.disconnect(model) }
            } label: {
                Label("Connection options", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(!model.active)
        }
        .frame(minHeight: 48)
        .padding(.horizontal, 8)
        .listRowBackground(Capsule().fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
            .padding(.vertical, 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .selectionDisabled()
        .listRowSeparator(.hidden)
    }

    private func connectionStatus(_ model: ServerModel) -> LocalizedStringKey {
        if model.error != nil { return "Connection failed" }
        if model.reconnecting { return "Reconnecting…" }
        return model.active ? "Connected" : "Disconnected"
    }
}

#endif
