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
    func mobileServerConnectionToolbar(tabs: ServerTabs?, navigationTitle: String) -> some View {
        if let tabs {
            if #available(iOS 27.1, *) {
                modifier(AdaptiveConnectionToolbar(tabs: tabs))
            } else {
                self.navigationTitle("").toolbar { mobileConnectionTitle(tabs: tabs) }
            }
        } else {
            self.navigationTitle(navigationTitle)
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

@available(iOS 27.1, *)
private struct AdaptiveConnectionToolbar: ViewModifier {
    let tabs: ServerTabs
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
                    mobileConnectionTitle(tabs: tabs)
                }
            }
    }
}

@ToolbarContentBuilder
private func mobileConnectionTitle(tabs: ServerTabs) -> some ToolbarContent {
    if #available(iOS 27.0, *), UIDevice.current.userInterfaceIdiom == .phone {
        ToolbarItem(placement: .topBarLeading) { MobileServerConnectionMenu(tabs: tabs) }
            .sharedBackgroundVisibility(.hidden)
            .visibilityPriority(.high)
    } else if #available(iOS 26.0, *) {
        ToolbarItem(placement: .topBarLeading) { MobileServerConnectionMenu(tabs: tabs) }
            .sharedBackgroundVisibility(.hidden)
    } else {
        ToolbarItem(placement: .topBarLeading) { MobileServerConnectionMenu(tabs: tabs) }
    }
}

struct MobileServerConnectionMenu: View {
    @ObservedObject var tabs: ServerTabs
    var iconOnly = false
    @State private var showingConnections = false
    @State private var openDraftAfterDismissal = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let selected = tabs.selected
        let phone = UIDevice.current.userInterfaceIdiom == .phone || iconOnly
        Group {
            if iconOnly && tabs.showsConnectionSwitcher {
                VerticalConnectionPopoverButton(
                    isPresented: $showingConnections,
                    connectionName: tabs.label(for: selected).title,
                    content: connectionPopover,
                )
                .frame(width: 44, height: 44)
            } else if phone && !iconOnly {
                PhoneConnectionTitleButton(
                    title: tabs.label(for: selected).title,
                    menu: tabs.showsConnectionSwitcher ? nil : UIMenu(children: [
                        UIAction(title: String(localized: "New Connection"), image: UIImage(systemName: "plus"),
                                 attributes: tabs.connection == nil ? [] : .disabled) { _ in
                            tabs.requestConnection()
                        },
                        UIAction(title: String(localized: "Disconnect"),
                                 image: UIImage(systemName: "bolt.horizontal.circle"),
                                 attributes: selected.model.active ? .destructive : [.destructive, .disabled]) { _ in
                            tabs.disconnect(selected.model)
                        },
                    ]),
                    openSwitcher: { showingConnections = true },
                )
                .frame(width: PhoneConnectionTitleButton.width(for: tabs.label(for: selected).title), height: 44)
                .fixedSize(horizontal: true, vertical: false)
                .popover(isPresented: $showingConnections) {
                    connectionPopover
                        .presentationCompactAdaptation(.popover)
                }
            } else {
                nativeMenu(selected: selected, phone: phone)
            }
        }
        .accessibilityHint("Connections")
        .accessibilityIdentifier("mobile-connection-switcher")
    }

    private func nativeMenu(selected: ServerTabs.Tab, phone: Bool) -> some View {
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
            if phone && !tabs.showsConnectionSwitcher {
                connectionActions(selected, disconnectTitle: "Disconnect")
            } else {
                Section {
                    connectionActions(selected, disconnectTitle: "Disconnect from Current")
                    if !phone && tabs.showsConnectionSwitcher {
                        Button("Disconnect from All", systemImage: "bolt.slash", role: .destructive) { tabs.disconnectAll() }
                            .disabled(!tabs.hasActiveConnection)
                    }
                } header: {
                    Text("Connections")
                }
            }
        } label: { triggerLabel }
    }

    @ViewBuilder private var triggerLabel: some View {
        let title = tabs.label(for: tabs.selected).title
        if iconOnly {
            Label("Connections", systemImage: "server.rack")
                .labelStyle(.iconOnly)
                .accessibilityValue(Text(verbatim: title))
        } else {
            HStack(spacing: 5) {
                Text(verbatim: title).font(.headline).lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
    }

    private var connectionRowHeight: CGFloat { typeSize.isAccessibilitySize ? 82 : 50 }
    private let popoverIconWidth: CGFloat = 20
    private let popoverIconSpacing: CGFloat = 11
    private let popoverLeadingInset: CGFloat = 28
    private let popoverTrailingInset: CGFloat = 12

    private var connectionPopover: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(tabs.entries) { tab in
                        popoverRow(tab)
                    }
                }
            }
            .frame(height: min(250, CGFloat(tabs.entries.count) * connectionRowHeight))
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                connectionPopoverAction("New Connection", icon: "plus") { openDraftAfterDismissal = true }
                    .disabled(tabs.connection != nil)
                connectionPopoverAction("Disconnect from Current", icon: "bolt.horizontal.circle", role: .destructive) {
                    tabs.disconnect(tabs.selected.model)
                }
                .disabled(!tabs.selected.model.active)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, popoverLeadingInset)
            .padding(.trailing, popoverTrailingInset)
        }
        .frame(idealWidth: 300, maxWidth: 340)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            ConnectionPopoverDismissal {
                guard openDraftAfterDismissal else { return }
                openDraftAfterDismissal = false
                tabs.requestConnection()
            }
        }
    }

    private func popoverRow(_ tab: ServerTabs.Tab) -> some View {
        let selected = tab.id == tabs.selected.id
        let label = tabs.label(for: tab)
        return HStack(alignment: .center, spacing: 2) {
            Button {
                showingConnections = false
                tabs.select(tab)
            } label: {
                HStack(alignment: .center, spacing: popoverIconSpacing) {
                    Image(systemName: selected ? "checkmark" : "server.rack")
                        .frame(width: popoverIconWidth)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: label.title).fontWeight(selected ? .semibold : .regular)
                        if let subtitle = label.subtitle ?? tab.model.currentRoom?.name {
                            Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if tab.model.unreadChat {
                        Text(tab.model.unreadChatCount.formatted()).font(.caption.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel("\(tab.model.unreadChatCount) unread messages")
                    }
                }
                .frame(height: connectionRowHeight, alignment: .center)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            ConnectionAudioActions(audio: tab.model.audio, connectionName: connectionTitle(tab),
                                   reconnecting: tab.model.reconnecting)
        }
        .frame(height: connectionRowHeight, alignment: .center)
        .padding(.leading, popoverLeadingInset)
        .padding(.trailing, popoverTrailingInset)
    }

    private func connectionPopoverAction(_ title: LocalizedStringKey, icon: String, role: ButtonRole? = nil,
                                         perform: @escaping () -> Void) -> some View {
        Button(role: role) {
            perform()
            showingConnections = false
        } label: {
            HStack(alignment: .center, spacing: popoverIconSpacing) {
                Image(systemName: icon)
                    .font(.body.weight(.regular))
                    .imageScale(.medium)
                    .frame(width: popoverIconWidth)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body)
                    .fontWeight(.regular)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(role == .destructive ? Color(uiColor: .systemRed) : Color.primary)
    }

    @ViewBuilder private func connectionActions(_ selected: ServerTabs.Tab,
                                               disconnectTitle: LocalizedStringKey) -> some View {
        Button("New Connection", systemImage: "plus") {
            tabs.requestConnection()
        }
        Button(disconnectTitle, systemImage: "bolt.horizontal.circle", role: .destructive) {
            tabs.disconnect(selected.model)
        }
        .disabled(!selected.model.active)
    }

    private func connectionTitle(_ tab: ServerTabs.Tab) -> String {
        let label = tabs.label(for: tab)
        return label.subtitle.map { "\(label.title) · \($0)" } ?? label.title
    }
}

private struct PhoneConnectionTitleButton: UIViewRepresentable {
    let title: String
    let menu: UIMenu?
    let openSwitcher: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.contentHorizontalAlignment = .leading
        button.addAction(UIAction { [weak coordinator = context.coordinator] _ in
            coordinator?.openSwitcher?()
        }, for: .touchUpInside)
        button.accessibilityIdentifier = "mobile-connection-switcher"
        button.accessibilityHint = String(localized: "Connections")
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.titleLineBreakMode = .byTruncatingTail
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attributes = incoming
            attributes.font = .preferredFont(forTextStyle: .headline)
            return attributes
        }
        configuration.image = UIImage(systemName: "chevron.down",
                                      withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small))
        configuration.imagePlacement = .trailing
        configuration.imagePadding = 5
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .label
        button.configuration = configuration
        button.accessibilityLabel = title
        button.menu = menu
        button.showsMenuAsPrimaryAction = menu != nil
        context.coordinator.openSwitcher = menu == nil ? openSwitcher : nil
    }

    static func width(for title: String) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .headline)
        let textWidth = (title as NSString).size(withAttributes: [.font: font]).width
        return min(176, max(88, ceil(textWidth) + 20))
    }

    final class Coordinator {
        var openSwitcher: (() -> Void)?
    }
}

// Requesting the form while a popover is still dismissing can lose its presentation.
private struct ConnectionPopoverDismissal: UIViewControllerRepresentable {
    let onDismissed: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onDismissed = onDismissed
    }

    final class Controller: UIViewController {
        var onDismissed: (() -> Void)?

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            onDismissed?()
        }
    }
}

// The vertical toolbar hosts its items outside the content layout. Anchor
// the popover to the actual UIKit control instead of a SwiftUI layout rect.
private struct VerticalConnectionPopoverButton<Content: View>: UIViewRepresentable {
    @Binding var isPresented: Bool
    let connectionName: String
    let content: Content

    func makeCoordinator() -> Coordinator { Coordinator(isPresented: $isPresented) }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "server.rack"), for: .normal)
        button.accessibilityLabel = String(localized: "Connections")
        button.accessibilityIdentifier = "mobile-connection-switcher"
        button.addAction(UIAction { [weak coordinator = context.coordinator] _ in
            coordinator?.isPresented.wrappedValue = true
        }, for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        button.accessibilityValue = connectionName
        let coordinator = context.coordinator
        coordinator.isPresented = $isPresented
        if !isPresented {
            coordinator.dismiss()
            return
        }
        if let hosting = coordinator.hosting {
            hosting.rootView = content
            return
        }
        guard let window = button.window, let presenter = window.rootViewController else { return }
        var top = presenter
        while let next = top.presentedViewController { top = next }
        let hosting = UIHostingController(rootView: content)
        hosting.modalPresentationStyle = .popover
        hosting.preferredContentSize = hosting.sizeThatFits(in: CGSize(width: 300, height: 380))
        guard let popover = hosting.popoverPresentationController else { return }
        popover.delegate = coordinator
        popover.sourceView = button
        popover.sourceRect = button.bounds
        popover.permittedArrowDirections = .right
        coordinator.hosting = hosting
        top.present(hosting, animated: true)
    }

    static func dismantleUIView(_ uiView: UIButton, coordinator: Coordinator) {
        coordinator.dismiss()
    }

    final class Coordinator: NSObject, UIPopoverPresentationControllerDelegate {
        var isPresented: Binding<Bool>
        weak var hosting: UIHostingController<Content>?

        init(isPresented: Binding<Bool>) { self.isPresented = isPresented }

        func dismiss() {
            hosting?.dismiss(animated: true)
            hosting = nil
        }

        func adaptivePresentationStyle(for controller: UIPresentationController) -> UIModalPresentationStyle { .none }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            hosting = nil
            isPresented.wrappedValue = false
        }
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
            ConnectionAudioActions(audio: model.audio,
                                   connectionName: subtitle.map { "\(label.title) · \($0)" } ?? label.title,
                                   reconnecting: model.reconnecting)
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
