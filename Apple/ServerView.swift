import SwiftUI

struct ServerView: View {
    @ObservedObject var model: ServerModel
    var tabSelected = true
    #if os(macOS)
    var tabs: ServerTabs? = nil
    var connections: ServerConnectionsSection? = nil
    #if DEBUG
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
                ConnectedServerView(model: model, pokeInbox: tabs?.pokeInbox ?? PokeInbox(), tabSelected: tabSelected, tabs: tabs, connections: connections)
                #else
                ConnectedServerView(model: model, pokeInbox: mobileTabs.pokeInbox, tabSelected: tabSelected, mobileTabs: mobileTabs)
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
enum RoomTreeDensity: String {
    case standard, compact

    static let storageKey = "roomTreeDensity"
}
#endif

struct RoomSearchMatch: Identifiable {
    let id: SidebarSelection
    let roomID: UInt64
    let name: String
    let context: String
    let generation: UInt64

    // Cache only name matches. Paths, member identities and generation always come from the live tree.
    final class Cache {
        private var key: (term: String, locale: Locale)?
        private var titleMatches = false
        private var memberIndices: [Int] = []

        @MainActor func matches(_ room: Room, term: String, locale: Locale) -> (Bool, [Int]) {
            if key?.term != term || key?.locale != locale {
                key = (term, locale)
                titleMatches = room.name.localizedStandardContains(term)
                memberIndices = room.memberDetails.indices.filter {
                    room.memberDetails[$0].name.localizedStandardContains(term)
                }
            }
            return (titleMatches, memberIndices)
        }
    }

    @MainActor static func find(_ query: String, in nodes: [RoomNode], generation: UInt64) -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let locale = Locale.current
        var matches: [Self] = []
        func append(_ nodes: [RoomNode], path: String) {
            for node in nodes {
                let title = node.room.name
                let (titleMatches, indices) = node.search.matches(node.room, term: term, locale: locale)
                if titleMatches {
                    matches.append(Self(id: .room(node.id), roomID: node.id, name: title,
                                        context: path, generation: generation))
                }
                let location = path.isEmpty ? title : "\(path) / \(title)"
                for index in indices {
                    let member = node.room.memberDetails[index]
                    let target = MemberSelection(member, generation: generation)
                    matches.append(Self(id: .member(target), roomID: node.id, name: member.name,
                                        context: location, generation: generation))
                }
                if let children = node.children { append(children, path: location) }
            }
        }
        append(nodes, path: "")
        return matches
    }
}

extension RoomNode {
    var isExpandable: Bool { children?.isEmpty == false || !room.memberDetails.isEmpty }
}

#if os(iOS)
extension View {
    @ViewBuilder func trackRoomScrollability(_ viewport: MobileRoomViewport) -> some View {
        if #available(iOS 18.0, *) {
            onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
                    > geometry.containerSize.height + 1
            } action: { _, scrollable in
                viewport.canScroll = scrollable
            }
        } else {
            self
        }
    }
}

final class MobileRoomViewport {
    var canScroll = true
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

private struct MobileRoomViewportKey: EnvironmentKey {
    static let defaultValue: MobileRoomViewport? = nil
}

extension EnvironmentValues {
    var mobileRoomViewport: MobileRoomViewport? {
        get { self[MobileRoomViewportKey.self] }
        set { self[MobileRoomViewportKey.self] = newValue }
    }
}
#endif

enum RoomTreeRowLayout {
    static let iconWidth: CGFloat = 18
    static let iconSpacing: CGFloat = 5
}

struct RoomRows<RoomMenu: View>: View {
    let nodes: [RoomNode]
    let current: UInt64?
    let expanded: (UInt64) -> Binding<Bool>
    let audio: VoiceAudio
    let generation: UInt64
    @Binding var selection: SidebarSelection?
    let memberDragScope: MemberDragScope?
    @ViewBuilder var roomMenu: (Room) -> RoomMenu
    #if os(iOS)
    @Environment(\.mobileRoomViewport) private var viewport
    #endif

    var body: some View {
        ForEach(nodes) { node in
            if node.isExpandable {
                DisclosureGroup(isExpanded: expanded(node.id)) {
                    if !node.room.memberDetails.isEmpty {
                        MemberPlaybackList(members: node.room.memberDetails, audio: audio,
                                           generation: generation, selection: $selection,
                                           room: node.id, memberDragScope: memberDragScope)
                    }
                    if let children = node.children {
                        RoomRows(nodes: children, current: current, expanded: expanded, audio: audio,
                                    generation: generation, selection: $selection, memberDragScope: memberDragScope,
                                    roomMenu: roomMenu)
                    }
                } label: { link(node) }
                .id(node.id)
            } else {
                link(node).id(node.id)
            }
        }
    }

    private func link(_ node: RoomNode) -> some View {
        NavigationLink(value: SidebarSelection.room(node.id)) {
            HStack {
                #if os(macOS)
                HStack(spacing: RoomTreeRowLayout.iconSpacing) {
                    Image(systemName: current == node.id ? "person.wave.2.fill" : "bubble.left")
                        .foregroundStyle(selection == .room(node.id) ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                        .frame(width: RoomTreeRowLayout.iconWidth)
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
                        .accessibilityLabel("Member count unavailable. Room not subscribed.")
                        .help("Member count unavailable. Room not subscribed.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            .contentShape(Rectangle())
            #endif
            .modifier(MemberRoomDrop(scope: memberDragScope, room: node.id))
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
        .contextMenu { roomMenu(node.room) }
        #endif
    }
}
