import SwiftUI

struct ServerView: View {
    @ObservedObject var model: ServerModel
    var tabSelected = true
    #if os(macOS)
    var tabs: ServerTabs? = nil
    var connections: ServerConnectionsSection? = nil
    #if DEBUG
    @State private var showingFilesPreview = false
    @State private var showingLogPreview = false
    @State private var showingPermissionPreview = false
    #endif
    @State private var managingIdentities = false
    @State private var managingContacts = false
    @State private var testingMicrophone = false
    #else
    let mobileTabs: ServerTabs
    #endif

    var body: some View {
        if model.server.isEmpty {
            #if os(macOS)
            if let tabs {
                MacConnectionsHome(model: model, tabs: tabs, tabSelected: tabSelected)
            } else {
                connectionForm
            }
            #else
            MobileConnectionsHome(model: model, tabs: mobileTabs)
            #endif
        } else {
            Group {
                #if os(macOS)
                ConnectedServerView(model: model, tabSelected: tabSelected, tabs: tabs, connections: connections)
                #else
                ConnectedServerView(model: model, tabSelected: tabSelected, mobileTabs: mobileTabs)
                #endif
            }
            .alert("Invite Privilege Key", isPresented: Binding(
                get: { tabSelected && model.invitePrivilegeKeyResult != nil },
                set: { if !$0 && tabSelected { model.invitePrivilegeKeyResult = nil } }
            ), presenting: model.invitePrivilegeKeyResult) { _ in
                Button("OK", role: .cancel) {}
            } message: { result in
                switch result {
                case .accepted: Text("Privilege key accepted.")
                case .failed(let message): Text(verbatim: message)
                }
            }
        }
    }

    #if os(macOS)
    private var connectionForm: some View {
        Form {
            Section("Connect to a server") {
                ConnectionAddressField(address: $model.address, nickname: $model.nickname,
                                       login: $model.login)
                TextField("Your nickname", text: $model.nickname)
                ConnectionLoginFields(login: $model.login)
                Button("Audio Settings", systemImage: "slider.horizontal.3") { testingMicrophone = true }
                    .sheet(isPresented: $testingMicrophone) { MicrophoneTestView(showsAudioSettings: true) }
                Button("Identities", systemImage: "person.text.rectangle") { managingIdentities = true }
                    .sheet(isPresented: $managingIdentities) { IdentityImportView(selectedUID: $model.selectedIdentityUID) }
                Button("Local contacts", systemImage: "person.2") { managingContacts = true }
                    .sheet(isPresented: $managingContacts) { LocalContactsView() }
            }
            .disabled(model.active)
            if model.active {
                ProgressView(model.reconnecting ? "Reconnecting…" : "Connecting…")
                Button("Cancel", action: model.disconnect)
            } else {
                Button("Connect", action: model.connect)
                    .disabled(ServerInvite.matches(model.address) || [model.address, model.nickname].contains {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    })
                    .keyboardShortcut(.defaultAction)
            }
            BookmarkSection(address: $model.address, nickname: $model.nickname,
                            identityUID: $model.selectedIdentityUID, login: $model.login)
                .disabled(model.active)
            #if DEBUG
            Button("Offline files") { showingFilesPreview = true }
                .sheet(isPresented: $showingFilesPreview) { OfflineFilesView() }
            Button("Offline server log") { showingLogPreview = true }
                .sheet(isPresented: $showingLogPreview) { OfflineServerLogView() }
            Button("Offline permission preview") { showingPermissionPreview = true }
                .sheet(isPresented: $showingPermissionPreview) { OfflinePermissionsView() }
            #endif
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
    }
    #endif
}

#if os(macOS)
enum ChannelTreeDensity: String {
    case standard, compact

    static let storageKey = "channelTreeDensity"
}
#endif

extension ChannelNode {
    var isExpandable: Bool { children?.isEmpty == false || !room.memberDetails.isEmpty }
}

#if os(iOS)
final class MobileChannelViewport {
    private var rows: [UInt64: CGFloat] = [:]
    private(set) var anchor: UInt64?
    var lastReveal: UUID?

    func update(_ id: UInt64, offset: CGFloat?) {
        rows[id] = offset
        if let first = rows.min(by: { $0.value < $1.value }) { anchor = first.key }
    }

    func reset() {
        rows.removeAll()
        anchor = nil
        lastReveal = nil
    }
}

private struct MobileChannelViewportKey: EnvironmentKey {
    static let defaultValue: MobileChannelViewport? = nil
}

extension EnvironmentValues {
    var mobileChannelViewport: MobileChannelViewport? {
        get { self[MobileChannelViewportKey.self] }
        set { self[MobileChannelViewportKey.self] = newValue }
    }
}
#endif

enum ChannelTreeRowLayout {
    static let iconWidth: CGFloat = 18
    static let iconSpacing: CGFloat = 5
}

struct ChannelRows<ChannelMenu: View>: View {
    let nodes: [ChannelNode]
    let current: UInt64?
    @Binding var expanded: Set<UInt64>
    let audio: VoiceAudio
    let generation: UInt64
    @Binding var selection: SidebarSelection?
    let memberDragScope: MemberDragScope?
    @ViewBuilder var channelMenu: (Room) -> ChannelMenu
    #if os(iOS)
    @Environment(\.mobileChannelViewport) private var viewport
    #endif

    var body: some View {
        ForEach(nodes) { node in
            if node.isExpandable {
                DisclosureGroup(isExpanded: Binding(get: { expanded.contains(node.id) }, set: { open in
                    if open { expanded.insert(node.id) } else { expanded.remove(node.id) }
                })) {
                    if !node.room.memberDetails.isEmpty {
                        MemberPlaybackList(members: node.room.memberDetails, audio: audio,
                                           generation: generation, selection: $selection,
                                           channel: node.id, memberDragScope: memberDragScope)
                    }
                    if let children = node.children {
                        ChannelRows(nodes: children, current: current, expanded: $expanded, audio: audio,
                                    generation: generation, selection: $selection, memberDragScope: memberDragScope,
                                    channelMenu: channelMenu)
                    }
                } label: { link(node) }
                .id(node.id)
            } else {
                link(node).id(node.id)
            }
        }
    }

    private func link(_ node: ChannelNode) -> some View {
        NavigationLink(value: SidebarSelection.channel(node.id)) {
            HStack {
                #if os(macOS)
                HStack(spacing: ChannelTreeRowLayout.iconSpacing) {
                    Image(systemName: current == node.id ? "person.wave.2.fill" : "bubble.left")
                        .foregroundStyle(selection == .channel(node.id) ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                        .frame(width: ChannelTreeRowLayout.iconWidth)
                        .accessibilityHidden(true)
                    Text(node.room.name)
                        .font(.body)
                }
                #else
                Label(node.room.name, systemImage: current == node.id ? "person.wave.2.fill" : "bubble.left")
                #endif
                Spacer(minLength: 4)
                if node.room.iconId != 0 {
                    ServerArtworkImage(source: .customIcon(node.room.iconId))
                }
                if node.room.subscribed || current == node.id {
                    if !node.room.members.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "person.fill")
                                .imageScale(.small)
                                .accessibilityHidden(true)
                            Text(node.room.members.count, format: .number)
                                .monospacedDigit()
                        }
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text("Visible members (\(node.room.members.count))"))
                    }
                } else {
                    Text(verbatim: "—").foregroundStyle(.secondary)
                        .accessibilityLabel("Member count unavailable. Channel not subscribed.")
                        .help("Member count unavailable. Channel not subscribed.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            .contentShape(Rectangle())
            #endif
            .modifier(MemberChannelDrop(scope: memberDragScope, channel: node.id))
            #if os(iOS)
            .onGeometryChange(for: CGFloat?.self) { proxy in
                let frame = proxy.frame(in: .scrollView(axis: .vertical))
                guard let bounds = proxy.bounds(of: .scrollView(axis: .vertical)),
                      frame.maxY > 0, frame.minY < bounds.height else { return nil }
                return frame.minY
            } action: { viewport?.update(node.id, offset: $0) }
            #endif
        }
        #if os(iOS)
        .contextMenu { channelMenu(node.room) }
        #endif
    }
}
