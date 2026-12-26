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

private struct IntercomBackBadge: ViewModifier {
    @ObservedObject var inbox: PokeInbox

    func body(content: Content) -> some View {
        let count = inbox.items.count
        content
            .accessibilityValue(Text(verbatim: count == 0 ? "" : String(localized: "Pokes") + " " + count.formatted()))
            // Reserve the badge space even when empty. A new poke must not move a held pad.
            #if os(iOS)
            .padding(.trailing, 16)
            #else
            .padding(.trailing, 32)
            #endif
            .overlay(alignment: .trailing) {
                if count > 0 {
                    PokeCountBadge(count: count)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

struct TalkGroupPanel: View {
    @ObservedObject var tabs: ServerTabs
    var expanded: Binding<Bool>? = nil

    var body: some View {
        TalkGroupPanelContent(tabs: tabs, source: tabs.selected.model.audio, expanded: expanded)
    }
}

private struct TalkGroupPanelContent: View {
    @ObservedObject var tabs: ServerTabs
    @ObservedObject var source: VoiceAudio
    let expanded: Binding<Bool>?
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var mobilePadHeight: CGFloat = 76
    @ScaledMetric(relativeTo: .body) private var mobilePadWidth: CGFloat = 140
    @ScaledMetric(relativeTo: .body) private var largePadHeight: CGFloat = 132
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    #endif
    @Environment(\.scenePhase) private var phase
    #if os(macOS)
    @Environment(\.controlActiveState) private var windowActivity
    @State private var showsLargeButtons = false
    #endif
    @State private var groups = TalkGroupStore().load()
    @State private var editing: TalkGroup?
    @State private var held: HeldGroup?
    @State private var sourceFailure: LocalizedStringKey?

    private var connectionsByAddress: [TalkGroup.Address: [ServerModel]] {
        Dictionary(grouping: tabs.entries.compactMap { tab in
            talkGroupAddress(tab.model).map { (address: $0, model: tab.model) }
        }, by: \.address).mapValues { $0.map(\.model) }
    }

    private struct HeldGroup {
        let id: UUID
        let token: UUID
        let source: VoiceAudio
        let models: [ServerModel]
        var routes: [Route] = []
        var opening: [Task<Void, Never>] = []
        var pendingRoutes: Int
        var didSignalStart = false
        var transmitting = false
        var continuous = false
    }

    private struct Route {
        let model: ServerModel
        let session: Session
        let generation: UInt64
        let relay: TalkGroupRoute

        @MainActor var isAvailable: Bool {
            model.connectedSession === session && model.generation == generation
                && !model.joining
                && model.currentRoom?.localMemberHasTalkPower == true
                && model.audio.microphoneEnabledForTab && model.audio.outputEnabledForTab
                && relay.isActive
        }
    }

    var body: some View {
        Group {
            #if os(iOS)
            GeometryReader { geometry in
                if let expanded, expanded.wrappedValue {
                    fullScreenPads(expanded: expanded)
                } else {
                    panel(size: geometry.size)
                }
            }
            #else
            if showsLargeButtons {
                largeButtonPanel
            } else {
                panel(size: .zero)
            }
            #endif
        }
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
        .onChange(of: tabs.selected.id) { _, _ in
            stop()
            sourceFailure = nil
        }
        .onChange(of: tabs.selected.model.reconnecting) { _, retrying in
            if retrying {
                stop()
                sourceFailure = nil
            }
        }
        .onChange(of: source.microphone) { _, microphone in
            if !microphone { stop() }
            sourceFailure = nil
        }
        .onChange(of: source.output) { _, output in
            if !output { stop() }
            sourceFailure = nil
        }
        #if os(macOS)
        .onChange(of: windowActivity) { _, activity in if activity != .key { stop() } }
        .onChange(of: groups.isEmpty) { _, empty in
            if empty { showLargeButtons(false) }
        }
        #endif
        .onChange(of: phase) { _, phase in if phase != .active { stop() } }
        .onDisappear { stop() }
        .task(id: held?.token) {
            guard let token = held?.token else { return }
            while !Task.isCancelled, let current = held, current.token == token {
                let waitingForFirstPacket = !current.didSignalStart && (current.pendingRoutes > 0 || !current.routes.isEmpty)
                do { try await Task.sleep(for: .milliseconds(waitingForFirstPacket ? 20 : 100)) } catch { return }
                refresh(token)
            }
        }
    }

    private func panel(size: CGSize) -> some View {
        let short = size.height > 0 && size.height < 340
        return VStack(alignment: .leading, spacing: short ? 4 : 12) {
            TalkGroupHistoryView(tabs: tabs, onPresentFilters: { stop() }) { intercomChannelActions }
                #if os(macOS)
                .frame(minHeight: 160, maxHeight: .infinity)
                #else
                .frame(maxHeight: .infinity)
                #endif
            Divider()
            if !groups.isEmpty && !source.microphone {
                Label(source.output ? LocalizedStringKey("Microphone Muted") : "Microphone and output muted", systemImage: "mic.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !groups.isEmpty && !source.output {
                Label("Output off · voice paused", systemImage: "speaker.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let sourceFailure {
                Label(sourceFailure, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if groups.isEmpty {
                newGroupButton
            } else {
                #if os(iOS)
                let width = max(1, size.width - 32)
                let columns = max(1, Int((width + 8) / (max(140, mobilePadWidth) + 8)))
                let rows = (groups.count + columns - 1) / columns
                let height = short ? min(84, mobilePadHeight * 0.8) : min(128, mobilePadHeight)
                let available = max(height, size.height * 0.36)
                ScrollView {
                    padRows(rows: rows, height: height, fullScreen: false)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(CGFloat(rows) * (height + 8) - 8, available))
                #else
                ViewThatFits(in: .vertical) {
                    pads().fixedSize(horizontal: false, vertical: true)
                    ScrollView { pads() }
                }
                .frame(maxHeight: 146)
                .fixedSize(horizontal: false, vertical: true)
                #endif
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, short ? 4 : 16)
    }

    private var newGroupButton: some View {
        Button {
            presentEditor(TalkGroup(name: ""))
        } label: {
            Label("New Intercom Channel", systemImage: "plus")
                #if os(iOS)
                .frame(maxWidth: .infinity, minHeight: 36)
                .multilineTextAlignment(.center)
                #endif
        }
        #if os(iOS)
        .buttonStyle(.borderedProminent)
        #endif
    }

    @ViewBuilder private var intercomChannelActions: some View {
        if !groups.isEmpty {
            #if os(iOS)
            Menu {
                Button {
                    presentEditor(TalkGroup(name: ""))
                } label: {
                    Label("New Intercom Channel", systemImage: "plus")
                }
                Divider()
                ForEach(groups) { group in
                    Button { presentEditor(group) } label: { Text(verbatim: group.name) }
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    Text("Manage").fixedSize()
                    Image(systemName: "ellipsis.circle").accessibilityLabel("Manage")
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            if let expanded {
                Button {
                    // Fence room audio before releasing a held pad, including VAD.
                    source.setIntercomOnly(true)
                    stop()
                    expanded.wrappedValue = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Full Screen Intercom"))
                .accessibilityIdentifier("intercom.fullScreen")
            }
            #else
            newGroupButton
                .labelStyle(.iconOnly)
                .help("New Intercom Channel")
            Button("Large Intercom Buttons", systemImage: "square.grid.2x2") { showLargeButtons(true) }
                .labelStyle(.iconOnly)
                .help("Large Intercom Buttons")
                .accessibilityIdentifier("intercom.largeButtons")
            #endif
        }
    }

    private func pads(columns: [GridItem] = [GridItem(.adaptive(minimum: 112), spacing: 8)],
                      height: CGFloat = 44) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(groups) { group in
                pad(group, height: height)
            }
        }
    }

    private func pad(_ group: TalkGroup, height: CGFloat, fullScreen: Bool = false) -> some View {
        TalkGroupPad(title: group.name, height: height, fullScreen: fullScreen, transmitting: held?.id == group.id && held?.transmitting == true,
                     continuous: held?.id == group.id && held?.continuous == true,
                     allowsContinuousTalk: group.allowsContinuousTalk,
                     reconnecting: tabs.selected.model.reconnecting,
                     microphoneEnabled: source.microphone, outputEnabled: source.output,
                     hasTargets: group.destinations.contains(where: \.hasTargets),
                     occupiedByAnotherIntercomChannel: held.map { $0.id != group.id } ?? false,
                     begin: { press(group) }, finish: finishPress, cancel: { stop(group.id) })
            #if os(macOS)
            .help(Text(verbatim: group.name))
            .contextMenu {
                Button("Edit") { presentEditor(group) }
            }
            #endif
            .accessibilityAction(named: Text("Edit")) { presentEditor(group) }
    }

    #if os(iOS)
    private func fullScreenPads(expanded: Binding<Bool>) -> some View {
        func leave() {
            stop()
            expanded.wrappedValue = false
        }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                // The iPad window controls remain at the leading edge even
                // when the full-screen pads hide the navigation bar.
                if isPad { Spacer().frame(width: 64) }
                Button(action: leave) {
                    Label("Back to Talk History", systemImage: "chevron.backward")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(Color.accentColor)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("intercom.backToHistory")
                .modifier(IntercomBackBadge(inbox: tabs.pokeInbox))
                if tabs.selected.model.reconnecting {
                    Label("Reconnecting…", systemImage: "arrow.clockwise")
                } else if let sourceFailure {
                    Label(sourceFailure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if !source.microphone {
                    Label(source.output ? LocalizedStringKey("Microphone Muted") : "Microphone and output muted", systemImage: "mic.slash")
                } else if !source.output {
                    Label("Output off · voice paused", systemImage: "speaker.slash")
                } else {
                    roomStatus
                }
                Spacer(minLength: 0)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
            .padding(.trailing, 16)
            GeometryReader { available in
                largePads(size: available.size, minimumHeight: isPad ? max(112, largePadHeight) : min(128, mobilePadHeight))
            }
            // Reserve the leading gutter for Back so an exit gesture cannot start transmission.
            .overlay(alignment: .leading) {
                Color.clear.frame(width: 16).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 12).onEnded { value in
                        if value.translation.width > 42 && value.translation.width > abs(value.translation.height) { leave() }
                    })
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAction(.escape, leave)
        .onAppear { if groups.isEmpty { leave() } }
        .onChange(of: groups.isEmpty) { _, empty in if empty { leave() } }
    }

    private var roomStatus: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Room microphone paused")
            if source.voiceActivated {
                Text("Voice activation resumes when you leave").font(.caption)
            } else if source.captureMode == .continuous {
                Text("Restart continuous room audio manually after leaving").font(.caption)
            }
        }
    }
    #else
    private var largeButtonPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button("Back to Talk History", systemImage: "chevron.backward") { showLargeButtons(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("intercom.backToHistory")
                    .fixedSize()
                    .modifier(IntercomBackBadge(inbox: tabs.pokeInbox))
                Spacer()
                if tabs.selected.model.reconnecting {
                    Label("Reconnecting…", systemImage: "arrow.clockwise")
                } else if let sourceFailure {
                    Label(sourceFailure, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            GeometryReader { geometry in
                largePads(size: geometry.size, minimumHeight: 112)
            }
        }
        .accessibilityAction(.escape) { showLargeButtons(false) }
    }

    private func showLargeButtons(_ show: Bool) {
        stop()
        showsLargeButtons = show
    }
    #endif

    private func largePads(size: CGSize, minimumHeight: CGFloat) -> some View {
        let inset: CGFloat = 16
        let gap: CGFloat = 8
        let width = max(1, size.width - 2 * inset)
        let height = max(1, size.height - 2 * inset)
        let count = groups.count
        #if os(macOS)
        // Prefer wider pads so names and the transmission state fit at narrow widths.
        let ideal = Int(sqrt(CGFloat(count) * width / (height * 1.45)).rounded())
        let columns = max(1, min(count, ideal, Int((width + gap) / (168 + gap))))
        #else
        let aspect: CGFloat = isPad ? 1.45 : 1
        let minimumWidth = max(isPad ? 180 : 132, mobilePadWidth)
        let ideal = count == 2 ? (width > height ? 2 : 1) : Int(sqrt(CGFloat(count) * width / (height * aspect)).rounded())
        let columns = max(1, min(count, ideal, Int((width + gap) / (minimumWidth + gap))))
        #endif
        let rows = max(1, (count + columns - 1) / columns)
        let padHeight = max(minimumHeight, (height - gap * CGFloat(rows - 1)) / CGFloat(rows))
        return ScrollView {
            padRows(rows: rows, height: padHeight, fullScreen: true)
                .padding(inset)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func padRows(rows: Int, height: CGFloat, fullScreen: Bool) -> some View {
        let perRow = groups.count / rows
        let remainder = groups.count % rows
        return LazyVStack(spacing: 8) {
            ForEach(0..<rows, id: \.self) { row in
                let first = row * perRow + min(row, remainder)
                let length = perRow + (row < remainder ? 1 : 0)
                HStack(spacing: 8) {
                    ForEach(groups[first..<(first + length)]) { group in
                        pad(group, height: height, fullScreen: fullScreen)
                    }
                }
            }
        }
    }

    private func presentEditor(_ group: TalkGroup) {
        stop()
        editing = group
    }

    private func save(_ group: TalkGroup) {
        stop(group.id)
        if let index = groups.firstIndex(where: { $0.id == group.id }) { groups[index] = group }
        else { groups.append(group) }
        TalkGroupStore().save(groups)
        editing = nil
    }

    private func remove(_ id: UUID) {
        stop(id)
        groups.removeAll { $0.id == id }
        TalkGroupStore().save(groups)
        editing = nil
    }

    private func press(_ group: TalkGroup) -> UUID? {
        if held?.id == group.id && held?.continuous == true {
            stop(group.id)
            return nil
        }
        return begin(group)
    }

    private func finishPress(_ token: UUID, keepsSending: Bool) {
        guard let held, held.token == token else { return }
        if keepsSending && (!held.routes.isEmpty || held.pendingRoutes > 0) {
            self.held?.continuous = true
        } else {
            stop(held.id)
        }
    }

    private func begin(_ group: TalkGroup) -> UUID? {
        guard !tabs.selected.model.reconnecting, held == nil, phase == .active else { return nil }
        #if os(macOS)
        guard windowActivity == .key else { return nil }
        #endif
        guard source.microphone, source.output else { return nil }
        sourceFailure = nil
        let history = TalkGroupHistory.shared
        let revision = history.revision
        let archive: @Sendable (Data, TalkDelivery, Date) -> Void = { pcm, delivery, date in
            Task { @MainActor in
                history.append([TalkGroupHistoryEntry(timestamp: date, outgoing: true, title: group.name,
                                                      targets: delivery.sent, notPlayedLive: false, pcm: pcm,
                                                      failedTargets: delivery.failed)], revision: revision)
            }
        }
        let token = UUID()
        let destinations = group.start { $0 }.routes
        let targets = destinations.map { TalkTargetSelection($0).snapshot(for: $0) }
        guard source.reserveTalkGroup(token) else {
            sourceFailure = "Intercom cannot use the microphone right now"
            return nil
        }

        let connections = connectionsByAddress
        let models = destinations.flatMap { connections[$0.address] ?? [] }
        held = HeldGroup(id: group.id, token: token, source: source, models: models,
                         pendingRoutes: destinations.count)
        func startRouting() {
            guard held?.token == token, source.startTalkGroupRouting(token, targets: targets, archive: archive) else { return }
            held?.opening = destinations.map { destination in
                let candidates = connections[destination.address] ?? []
                return Task {
                    await openRoute(destination, among: candidates, hold: token)
                    routeOpeningFinished(token)
                }
            }
        }
        if group.allowsContinuousTalk {
            startRouting()
        } else {
            held?.opening = [Task {
                do { try await Task.sleep(for: TalkGroupPress.activationDelay) } catch { return }
                startRouting()
            }]
        }
        return token
    }

    private func routeOpeningFinished(_ token: UUID) {
        guard let current = held, current.token == token else { return }
        held?.pendingRoutes -= 1
        if current.continuous && current.pendingRoutes == 1 && current.routes.isEmpty {
            stop(current.id)
        }
    }

    private func openRoute(_ destination: TalkGroup.Destination, among candidates: [ServerModel], hold: UUID) async {
        for model in candidates {
            guard !Task.isCancelled, let current = held, current.token == hold,
                  current.source.activeTalkGroup == hold else { return }
            guard let session = model.connectedSession, !model.joining,
                  model.currentRoom?.audioSupported == true,
                  model.currentRoom?.localMemberHasTalkPower == true,
                  model.audio.microphoneEnabledForTab, model.audio.outputEnabledForTab,
                  AvailableTalkTargets(model.rooms).resolve(destination) != nil else { continue }

            let generation = model.generation
            guard await model.waitForIntercomReturn(hold, session: session, generation: generation) else { continue }
            guard !Task.isCancelled, held?.token == hold, current.source.activeTalkGroup == hold else {
                model.endIntercomReturn(hold)
                return
            }
            guard model.connectedSession === session, model.generation == generation, !model.joining,
                  model.currentRoom?.audioSupported == true, model.currentRoom?.localMemberHasTalkPower == true,
                  model.audio.microphoneEnabledForTab, model.audio.outputEnabledForTab,
                  let voice = model.audio.voice,
                  let resolved = AvailableTalkTargets(model.rooms).resolve(destination) else {
                model.endIntercomReturn(hold)
                continue
            }
            let token = voice.beginGroupWhisper(targets: resolved.wire)
            guard token != 0 else {
                model.endIntercomReturn(hold)
                continue
            }
            let relay = TalkGroupRoute(voice: voice, token: token, snapshot: resolved.snapshot)
            guard current.source.addTalkGroupRoute(relay, hold: hold) else {
                relay.close()
                model.endIntercomReturn(hold)
                return
            }
            held?.routes.append(Route(model: model, session: session, generation: generation, relay: relay))
            return
        }
    }

    private func refresh(_ token: UUID) {
        guard var current = held, current.token == token else { return }
        guard current.source.activeTalkGroup == token else { stop(current.id); return }
        current.routes.removeAll { route in
            guard !route.isAvailable else { return false }
            route.relay.close()
            route.model.endIntercomReturn(token)
            return true
        }
        if current.continuous && current.routes.isEmpty && current.pendingRoutes == 0 {
            stop(current.id)
            return
        }
        current.transmitting = current.routes.contains { $0.relay.hasSent }
        if current.transmitting && !current.didSignalStart {
            current.didSignalStart = true
            current.source.signalIntercom(.start)
        } else if current.didSignalStart && current.routes.isEmpty && current.pendingRoutes == 0 {
            current.didSignalStart = false
            current.source.signalIntercom(.end)
        }
        if current.routes.count != held?.routes.count || current.transmitting != held?.transmitting
            || current.didSignalStart != held?.didSignalStart {
            held = current
        }
    }

    private func stop(_ id: UUID? = nil) {
        guard let held, id == nil || held.id == id else { return }
        self.held = nil
        held.opening.forEach { $0.cancel() }
        let failed = held.source.endTalkGroup(held.token)
        held.models.forEach { $0.endIntercomReturn(held.token) }
        if failed && SoundEvent.intercomFailed.isEnabled() {
            if held.didSignalStart { IntercomCue.end.playHaptic() }
            held.source.signalSound(.intercomFailed)
        } else if held.didSignalStart {
            held.source.signalIntercom(.end)
        }
    }

}

@MainActor private func talkGroupAddress(_ model: ServerModel) -> TalkGroup.Address? {
    guard let server = model.roomTreeServerKey, !model.identityUID.isEmpty else { return nil }
    return TalkGroup.Address(server: server, identity: model.identityUID)
}

private struct TalkGroupPad: View {
    let title: String
    let height: CGFloat
    let fullScreen: Bool
    let transmitting: Bool
    let continuous: Bool
    let allowsContinuousTalk: Bool
    let reconnecting: Bool
    let microphoneEnabled: Bool
    let outputEnabled: Bool
    let hasTargets: Bool
    let occupiedByAnotherIntercomChannel: Bool
    let begin: () -> UUID?
    let finish: (UUID, Bool) -> Void
    let cancel: () -> Void
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var stackedHeight: CGFloat = 116
    @ScaledMetric(relativeTo: .body) private var twoLineHeight: CGFloat = 72
    #else
    private let stackedHeight: CGFloat = 112
    #endif
    @GestureState private var pointerDown = false
    @FocusState private var focused: Bool
    @State private var input: Input?

    private enum InputKind { case pointer, keyboard }

    private struct Input {
        let id = UUID()
        let kind: InputKind
        var press: TalkGroupPress?
    }

    private var canTransmit: Bool { !reconnecting && microphoneEnabled && outputEnabled && hasTargets && !occupiedByAnotherIntercomChannel }
    private var isTransmitting: Bool { canTransmit && transmitting }

    private var icon: String {
        if reconnecting { return "arrow.clockwise" }
        if !microphoneEnabled { return "mic.slash" }
        if !outputEnabled { return "speaker.slash" }
        if continuous { return "stop.fill" }
        return isTransmitting ? "waveform" : "mic"
    }

    private var accessibilityStatus: LocalizedStringKey {
        if reconnecting { return "Reconnecting…" }
        if !microphoneEnabled { return outputEnabled ? "Microphone Muted" : "Microphone and output muted" }
        if !outputEnabled { return "Output off · voice paused" }
        if !hasTargets { return "No Targets" }
        if occupiedByAnotherIntercomChannel { return "Another intercom channel is active" }
        if continuous { return "Continuous Intercom" }
        if isTransmitting { return "Transmitting…" }
        return allowsContinuousTalk ? "Tap or Hold to Talk" : "Hold to Talk"
    }

    var body: some View {
        Group {
            if fullScreen && height >= stackedHeight {
                VStack(spacing: 6) {
                    #if os(macOS)
                    actionIcon.font(height >= 180 ? .largeTitle : .title2)
                    Text(verbatim: title).font(height >= 180 ? .title2.weight(.semibold) : .headline)
                        .lineLimit(2).truncationMode(.middle)
                    Text(continuous ? "Tap to Stop" : accessibilityStatus)
                        .font(.callout).lineLimit(2)
                        .foregroundStyle(isTransmitting ? Color.white : Color.secondary)
                    #else
                    let roomy = height >= stackedHeight * 1.55
                    actionIcon.font(roomy ? .largeTitle : .title2)
                    Text(verbatim: title).font(roomy ? .title2.weight(.semibold) : .headline)
                        .lineLimit(roomy ? 3 : 2).truncationMode(.middle).minimumScaleFactor(0.8)
                    Text(continuous ? "Tap to Stop" : accessibilityStatus)
                        .font(roomy ? .callout : .caption).lineLimit(roomy ? 2 : 1)
                    #endif
                }
                .multilineTextAlignment(.center)
            } else { compactLabel }
        }
        .font(.callout.weight(.semibold))
        #if os(iOS)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        #else
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, minHeight: height)
        #endif
        .foregroundStyle(isTransmitting ? Color.white : canTransmit ? Color.primary : Color.secondary)
        .background(isTransmitting ? Color.green : continuous ? Color.accentColor.opacity(0.24)
                    : Color.secondary.opacity(canTransmit ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        #if os(iOS)
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8))
        .hoverEffect(.highlight, isEnabled: UIDevice.current.userInterfaceIdiom == .pad && canTransmit)
        #endif
        // Disable only the send gesture so a muted or occupied pad still supports editing.
        .gesture(DragGesture(minimumDistance: 0)
            .updating($pointerDown) { _, value, _ in value = true }
            .onChanged { value in
                startInput(.pointer)
                input?.press?.trackMovement(hypot(value.translation.width, value.translation.height))
            }
            .onEnded { value in
                completeInput(.pointer, completed: true,
                              releaseDistance: hypot(value.translation.width, value.translation.height))
            },
            including: canTransmit ? .all : .none)
        .onChange(of: pointerDown) { _, down in
            guard !down, let current = input, current.kind == .pointer else { return }
            Task { @MainActor in
                // Let the gesture's normal onEnded resolve a tap first.
                await Task.yield()
                if !pointerDown && input?.id == current.id { completeInput(.pointer, completed: false) }
            }
        }
        .onChange(of: canTransmit) { _, available in if !available { cancelInput() } }
        .focusable(canTransmit).focused($focused)
        .onChange(of: focused) { _, value in if !value { cancelInput() } }
        .onKeyPress(.space, phases: [.down, .up]) { key in
            guard canTransmit else { return .ignored }
            if key.phase == .down { startInput(.keyboard) }
            else { completeInput(.keyboard, completed: true) }
            return .handled
        }
        .onDisappear(perform: cancelInput)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(accessibilityStatus))
        .accessibilityActions {
            if canTransmit && allowsContinuousTalk {
                Button(continuous ? "Stop Intercom" : "Start Intercom") {
                    if let token = begin() { finish(token, true) }
                }
            }
        }
    }

    private var actionIcon: some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
            if allowsContinuousTalk && !continuous && !isTransmitting {
                Image(systemName: "infinity")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }

    private var compactLabel: some View {
        HStack(spacing: 6) {
            actionIcon
            VStack(spacing: 1) {
                #if os(iOS)
                Text(verbatim: title)
                    .lineLimit(height >= twoLineHeight ? 2 : 1)
                    .multilineTextAlignment(.center)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.8)
                Text(continuous ? "Tap to Stop" : accessibilityStatus)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .layoutPriority(1)
                #else
                Text(verbatim: title).lineLimit(1)
                if continuous || isTransmitting {
                    Text(continuous ? "Tap to Stop" : "Transmitting…")
                        .font(.caption)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                #endif
            }
        }
    }

    private func startInput(_ kind: InputKind) {
        guard input == nil, canTransmit else { return }
        let press = begin().map { TalkGroupPress(token: $0, startedAt: .now) }
        input = Input(kind: kind, press: press)
    }

    private func completeInput(_ kind: InputKind, completed: Bool, releaseDistance: CGFloat = 0) {
        guard let current = input, current.kind == kind else { return }
        input = nil
        if let press = current.press {
            let keepsSending = press.keepsSending(at: .now, allowsContinuousTalk: allowsContinuousTalk,
                                                 completed: completed && canTransmit,
                                                 releaseDistance: releaseDistance)
            finish(press.token, keepsSending)
        }
    }

    private func cancelInput() {
        input = nil
        cancel()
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
                Toggle("Allow Continuous Talk", isOn: $group.allowsContinuousTalk)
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
            Toggle("Allow Continuous Talk", isOn: $group.allowsContinuousTalk)
            VStack(alignment: .leading, spacing: 8) {
                Text("Targets").font(.headline)
                if group.destinations.isEmpty {
                    Text("Choose the people, rooms, or groups that should receive this intercom channel.")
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
                    .keyboardShortcut(.cancelAction)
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
        ForEach(destination.rooms.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }), id: \.key) { entry in
            targetRow(entry.value, icon: "bubble") {
                let _ = editDestination(destination.id) { $0.rooms.removeValue(forKey: entry.key) }
            }
        }
        ForEach((destination.serverGroups ?? [:]).sorted(by: { $0.value < $1.value }), id: \.key) { entry in
            targetRow(entry.value, icon: "person.3") {
                editDestination(destination.id) { $0.serverGroups?.removeValue(forKey: entry.key) }
            }
        }
        ForEach((destination.roomGroups ?? [:]).sorted(by: { $0.value < $1.value }), id: \.key) { entry in
            targetRow(entry.value, icon: "person.2") {
                editDestination(destination.id) { $0.roomGroups?.removeValue(forKey: entry.key) }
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
