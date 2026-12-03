import SwiftUI

struct TalkGroupRadioIcon: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / 15, rect.height / 17)
        let x = rect.midX - 7.5 * scale
        let y = rect.midY - 8.5 * scale
        func point(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
            CGPoint(x: x + dx * scale, y: y + dy * scale)
        }
        var path = Path()
        path.addRoundedRect(in: CGRect(x: x + 3.4 * scale, y: y + 4.6 * scale,
                                       width: 8.4 * scale, height: 11 * scale),
                            cornerSize: CGSize(width: 1.5 * scale, height: 1.5 * scale))
        path.move(to: point(5.2, 4.6))
        path.addLine(to: point(5.2, 1.1))
        path.move(to: point(8.8, 3.2))
        path.addLine(to: point(10.6, 3.2))
        path.move(to: point(1.8, 7.1))
        path.addLine(to: point(1.8, 9.6))
        for dy: CGFloat in [8.1, 10.1, 12.1] {
            path.move(to: point(5.9, dy))
            path.addLine(to: point(9.3, dy))
        }
        return path
    }
}

struct TalkGroupPanel: View {
    @ObservedObject var tabs: ServerTabs
    @Environment(\.scenePhase) private var phase
    #if os(macOS)
    @Environment(\.controlActiveState) private var windowActivity
    #endif
    @State private var groups = TalkGroupStore().load()
    @State private var editing: TalkGroup?
    @State private var held: HeldGroup?
    @State private var unavailable: [String] = []
    @State private var sourceFailure: LocalizedStringKey?

    private struct HeldGroup {
        let id: UUID
        let source: VoiceAudio
        var routes: [Route]
        var transmitting = false
    }

    private struct Route {
        let destination: TalkGroup.Destination
        let model: ServerModel
        let session: Session
        let generation: UInt64
        let relay: TalkGroupRoute

        @MainActor var isAvailable: Bool {
            model.connectedSession === session && model.generation == generation
                && !model.joining && model.currentRoom?.localMemberHasTalkPower == true
                && model.audio.microphoneEnabledForTab && model.audio.outputEnabledForTab
                && relay.isActive
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TalkGroupHistoryView(tabs: tabs, onPresentFilters: { stop() }) { channelActions }
                .frame(minHeight: 160, maxHeight: .infinity)
            Divider()
            if let sourceFailure {
                Label(sourceFailure, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            } else if !unavailable.isEmpty {
                Label {
                    Text("Could not send to: \(unavailable.joined(separator: ", "))")
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }.font(.caption).foregroundStyle(.orange)
            }
            if groups.isEmpty {
                newGroupButton
            } else {
                ViewThatFits(in: .vertical) {
                    pads.fixedSize(horizontal: false, vertical: true)
                    ScrollView { pads }
                }
                .frame(maxHeight: 146)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
        .sheet(item: $editing) { draft in
            TalkGroupEditor(group: draft, tabs: tabs, isNew: !groups.contains { $0.id == draft.id },
                               save: save, remove: remove)
        }
        .task(id: tabs.entries.compactMap { talkGroupAddress($0.model) }) {
            // A legacy selection was keyed by server and identity, which become known on connection.
            for tab in tabs.entries {
                guard let address = talkGroupAddress(tab.model) else { continue }
                let account = ChatAccount(server: address.server, identity: address.identity)
                let label = tabs.label(for: tab).title
                if TalkGroupStore().migrateTargets(key: "whisperTargets.v1." + account.fileName,
                                                   address: address, name: label) {
                    groups = TalkGroupStore().load()
                }
            }
        }
        .onChange(of: tabs.selected.id) { _, _ in stop() }
        #if os(macOS)
        .onChange(of: windowActivity) { _, activity in if activity != .key { stop() } }
        #endif
        .onChange(of: phase) { _, phase in if phase != .active { stop() } }
        .onDisappear { stop() }
        .task(id: held?.id) {
            guard let id = held?.id else { return }
            while !Task.isCancelled, held?.id == id {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                refresh(id)
            }
        }
    }

    private var newGroupButton: some View {
        Button("New Intercom Channel", systemImage: "plus") {
            editing = TalkGroup(name: "")
        }
        .disabled(held != nil)
    }

    @ViewBuilder private var channelActions: some View {
        #if os(iOS)
        if !groups.isEmpty {
            Button { editing = TalkGroup(name: "") } label: {
                channelActionLabel("New Intercom Channel", icon: "plus")
            }
            .disabled(held != nil)
            if let only = groups.first, groups.count == 1 {
                Button { editing = only } label: {
                    channelActionLabel("Edit Intercom Channel", icon: "pencil")
                }
                .disabled(held != nil)
            } else {
                Menu {
                    ForEach(groups) { group in
                        Button { editing = group } label: { Text(verbatim: group.name) }
                    }
                } label: {
                    channelActionLabel("Edit Intercom Channel", icon: "pencil")
                }
                .disabled(held != nil)
            }
        }
        #else
        EmptyView()
        #endif
    }

    #if os(iOS)
    private func channelActionLabel(_ title: LocalizedStringKey, icon: String) -> some View {
        Label(title, systemImage: icon)
            .labelStyle(.iconOnly)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
    #endif

    private var pads: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(groups) { group in
                TalkGroupPad(title: group.name, holding: held?.id == group.id && held?.transmitting == true,
                             enabled: group.destinations.contains(where: \.hasTargets),
                             begin: { begin(group) }, end: { stop(group.id) })
                    #if os(macOS)
                    .help(Text(verbatim: group.name))
                    .contextMenu {
                        Button("Edit") { editing = group }.disabled(held != nil)
                    }
                    #endif
                    .accessibilityAction(named: Text("Edit")) {
                        if held == nil { editing = group }
                    }
            }
            #if os(macOS)
            Button {
                editing = TalkGroup(name: "")
            } label: {
                Label("New Intercom Channel", systemImage: "plus")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.separator)
                    .allowsHitTesting(false)
            }
            .disabled(held != nil)
            #endif
        }
    }

    private func save(_ group: TalkGroup) {
        if let index = groups.firstIndex(where: { $0.id == group.id }) { groups[index] = group }
        else { groups.append(group) }
        TalkGroupStore().save(groups)
        editing = nil
    }

    private func remove(_ id: UUID) {
        groups.removeAll { $0.id == id }
        TalkGroupStore().save(groups)
        editing = nil
    }

    private func begin(_ group: TalkGroup) {
        guard held == nil, phase == .active else { return }
        #if os(macOS)
        guard windowActivity == .key else { return }
        #endif
        let source = tabs.selected.model.audio
        unavailable = []
        sourceFailure = nil
        guard source.microphone else { sourceFailure = "Turn on the microphone to use intercom"; return }
        guard source.output else { sourceFailure = "Turn on audio output to use intercom"; return }
        var startedRoutes: [Route] = []
        let history = TalkGroupHistory.shared
        let revision = history.revision
        let archive: @Sendable (Data, [String], Date) -> Void = { pcm, targets, date in
            Task { @MainActor in
                history.append([TalkGroupHistoryEntry(timestamp: date, outgoing: true, title: group.name,
                                                      targets: targets, notPlayedLive: false, pcm: pcm)], revision: revision)
            }
        }
        let started = source.beginTalkGroup(group.id, open: {
            let dispatch = group.start { destination -> Route? in
                for tab in tabs.entries where talkGroupAddress(tab.model) == destination.address {
                    let model = tab.model
                    guard let session = model.connectedSession, !model.joining,
                          model.currentRoom?.audioSupported == true,
                          model.currentRoom?.localMemberHasTalkPower == true,
                          model.audio.microphoneEnabledForTab, model.audio.outputEnabledForTab,
                          let voice = model.audio.voice else { continue }
                    let available = AvailableTalkTargets(model.channels)
                    guard let resolved = available.resolve(TalkTargetSelection(destination)) else { continue }
                    let token = voice.beginGroupWhisper(targets: resolved.wire)
                    guard token != 0 else { continue }
                    if resolved.partial { markUnavailable(destination.serverName) }
                    let relay = TalkGroupRoute(voice: voice, token: token,
                                               targetLabel: destination.serverName + ": " + resolved.names.joined(separator: ", "))
                    return Route(destination: destination, model: model, session: session,
                                 generation: model.generation, relay: relay)
                }
                return nil
            }
            dispatch.unavailable.forEach { markUnavailable($0.serverName) }
            startedRoutes = dispatch.routes
            return startedRoutes.map(\.relay)
        }, archive: archive)
        if started { held = HeldGroup(id: group.id, source: source, routes: startedRoutes) }
        else { sourceFailure = "Intercom cannot use the microphone right now" }
    }

    private func refresh(_ id: UUID) {
        guard var current = held, current.id == id else { return }
        guard current.source.activeTalkGroup == id else { stop(id); return }
        current.routes.removeAll { route in
            guard !route.isAvailable else { return false }
            route.relay.close()
            markUnavailable(route.destination.serverName)
            return true
        }
        current.transmitting = current.routes.contains { $0.relay.hasSent }
        if current.routes.count != held?.routes.count || current.transmitting != held?.transmitting {
            held = current
        }
    }

    private func markUnavailable(_ name: String) {
        if !unavailable.contains(name) { unavailable.append(name) }
    }

    private func stop(_ id: UUID? = nil) {
        guard let held, id == nil || held.id == id else { return }
        self.held = nil
        held.source.endTalkGroup(held.id)
        held.routes.forEach { $0.relay.close() }
    }
}

@MainActor private func talkGroupAddress(_ model: ServerModel) -> TalkGroup.Address? {
    guard let server = model.channelTreeServerKey, !model.identityUID.isEmpty else { return nil }
    return TalkGroup.Address(server: server, identity: model.identityUID)
}

private struct TalkGroupPad: View {
    let title: String
    let holding: Bool
    let enabled: Bool
    let begin: () -> Void
    let end: () -> Void
    @GestureState private var pressed = false
    @FocusState private var focused: Bool

    var body: some View {
        Label {
            if holding { Text("Transmitting…") }
            else { Text(verbatim: title).lineLimit(1) }
        } icon: {
            Image(systemName: holding ? "waveform" : "mic")
        }
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(holding ? Color.white : Color.primary)
            .background(holding ? Color.green : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($pressed) { _, value, _ in value = true })
            .onChange(of: pressed) { _, value in if value { begin() } else { end() } }
            .focusable().focused($focused)
            .onChange(of: focused) { _, value in if !value { end() } }
            .onKeyPress(.space, phases: [.down, .up]) { key in
                if key.phase == .down { begin() } else { end() }
                return .handled
            }
            .onDisappear(perform: end)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(holding ? "Transmitting…" : "Hold to Talk"))
            .disabled(!enabled)
    }
}

private struct TalkGroupEditor: View {
    @State var group: TalkGroup
    @ObservedObject var tabs: ServerTabs
    let isNew: Bool
    let save: (TalkGroup) -> Void
    let remove: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var confirmsRemoval = false

    private var connections: [ServerTabs.Tab] {
        tabs.entries.filter { $0.model.connectedSession != nil && talkGroupAddress($0.model) != nil }
    }

    var body: some View {
        editor
        .confirmationDialog("Delete this intercom channel?", isPresented: $confirmsRemoval, titleVisibility: .visible) {
            Button("Delete Intercom Channel", role: .destructive) { remove(group.id) }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $choosing) {
            TalkTargetsView(routes: targetRoutes, destinations: $group.destinations)
        }
    }

    private var targetRoutes: [TalkTargetRoute] {
        var seen = Set<TalkGroup.Address>()
        let routes = connections.compactMap { tab -> TalkTargetRoute? in
            guard let address = talkGroupAddress(tab.model), seen.insert(address).inserted else { return nil }
            return TalkTargetRoute(id: address, model: tab.model, serverName: tabs.label(for: tab).title)
        }
        return routes.sorted {
            if $0.serverName != $1.serverName { return $0.serverName.localizedStandardCompare($1.serverName) == .orderedAscending }
            if $0.id.server != $1.id.server { return $0.id.server < $1.id.server }
            return $0.model.nickname.localizedStandardCompare($1.model.nickname) == .orderedAscending
        }
    }

    private var canSave: Bool {
        !group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            group.destinations.contains(where: \.hasTargets)
    }

    private func saveDraft() {
        group.name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        save(group)
    }

    private func connectionTitle(_ tab: ServerTabs.Tab) -> String {
        let label = tabs.label(for: tab)
        return label.subtitle.map { label.title + " · " + $0 } ?? label.title
    }

    private var addTargets: some View {
        Button("Add Targets", systemImage: "plus") { choosing = true }
            .disabled(connections.isEmpty)
    }

    @ViewBuilder private var editor: some View {
        #if os(iOS)
        NavigationStack {
            Form {
                Section("Intercom Channel Name") {
                    TextField("Intercom Channel Name", text: $group.name)
                        .submitLabel(.done)
                }
                Section {
                    addTargets
                } header: {
                    Text("Targets")
                } footer: {
                    if connections.isEmpty { Text("Connect to a server to add targets.") }
                }
                ForEach(group.destinations) { destination in
                    Section {
                        destinationRows(destination)
                    } header: {
                        let tab = connections.first { talkGroupAddress($0.model) == destination.address }
                        Text(verbatim: tab.map(connectionTitle) ?? destination.serverName)
                    }
                }
                if !isNew {
                    Section {
                        Button("Delete Intercom Channel", role: .destructive) { confirmsRemoval = true }
                    }
                }
            }
            .navigationTitle(isNew ? "New Intercom Channel" : "Edit Intercom Channel")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: saveDraft).disabled(!canSave)
                }
            }
        }
        #else
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Intercom Channel" : "Edit Intercom Channel").font(.title2.weight(.semibold))
            HStack(spacing: 12) {
                Text("Intercom Channel Name").font(.callout.weight(.medium))
                TextField("Intercom Channel Name", text: $group.name)
                    .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Targets").font(.headline)
                if group.destinations.isEmpty {
                    Text("Choose the people, TS channels, or groups that should receive this intercom channel.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 13) {
                            ForEach(group.destinations) { destination in destinationSection(destination) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 80, maxHeight: 260)
                }
                addTargets
                if connections.isEmpty {
                    Text("Connect to a server to add targets.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                if !isNew {
                    Button("Delete Intercom Channel", role: .destructive) { confirmsRemoval = true }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button(isNew ? "Create Intercom Channel" : "Done", action: saveDraft)
                    .keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
        .padding(18)
        .frame(minWidth: 460, idealWidth: 490)
        #endif
    }

    private func destinationSection(_ destination: TalkGroup.Destination) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: destination.serverName).font(.callout.weight(.semibold))
            destinationRows(destination)
        }
    }

    @ViewBuilder private func destinationRows(_ destination: TalkGroup.Destination) -> some View {
        ForEach(destination.members.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }), id: \.key) { entry in
            targetRow(entry.value, icon: "person") {
                let _ = editDestination(destination.id) { $0.members.removeValue(forKey: entry.key) }
            }
        }
        ForEach(destination.channels.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }), id: \.key) { entry in
            targetRow(entry.value, icon: "bubble") {
                let _ = editDestination(destination.id) { $0.channels.removeValue(forKey: entry.key) }
            }
        }
        ForEach((destination.serverGroups ?? [:]).sorted(by: { $0.value < $1.value }), id: \.key) { entry in
            targetRow(entry.value, icon: "person.3") {
                editDestination(destination.id) { $0.serverGroups?.removeValue(forKey: entry.key) }
            }
        }
        ForEach((destination.channelGroups ?? [:]).sorted(by: { $0.value < $1.value }), id: \.key) { entry in
            targetRow(entry.value, icon: "person.2") {
                editDestination(destination.id) { $0.channelGroups?.removeValue(forKey: entry.key) }
            }
        }
    }

    private func targetRow(_ name: String, icon: String, remove: @escaping () -> Void) -> some View {
        HStack {
            Label { Text(verbatim: name) } icon: { Image(systemName: icon).foregroundStyle(.secondary) }
            Spacer(minLength: 8)
            Button(action: remove) {
                Image(systemName: "minus.circle")
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
            }
                .buttonStyle(.borderless)
                .help(Text("Remove Target"))
                .accessibilityLabel(Text("Remove Target: \(name)"))
        }
        #if os(macOS)
        .padding(.leading, 8)
        #endif
    }

    @discardableResult
    private func editDestination<T>(_ address: TalkGroup.Address,
                                    edit: (inout TalkGroup.Destination) -> T) -> T? {
        guard let index = group.destinations.firstIndex(where: { $0.address == address }) else { return nil }
        let result = edit(&group.destinations[index])
        if !group.destinations[index].hasTargets { group.destinations.remove(at: index) }
        return result
    }
}
