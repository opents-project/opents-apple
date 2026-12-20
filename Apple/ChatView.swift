import SwiftUI

#if os(iOS)
// Keep reading positions across navigation container changes without publishing every scroll.
final class ChatScrollPositions {
    private var anchors: [ChatAccount: [ChatConversation: UUID]] = [:]

    func position(for scope: ChatConversation, account: ChatAccount) -> Binding<UUID?> {
        Binding(get: { self.anchors[account]?[scope] },
                set: { self.anchors[account, default: [:]][scope] = $0 })
    }
}
#endif

struct ChatView: View {
    private struct SearchContext: Equatable {
        let account: ChatAccount
        let conversation: ChatConversation
    }

    @ObservedObject var model: ServerModel
    @Binding var selection: ChatConversation?
    let viewRoom: (UInt64) -> Void
    let writeOffline: (String, String) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var composing: Bool
    @FocusState private var searchFocused: Bool
    @State private var searchContext: SearchContext?
    @State private var searchQuery = ""
    @State private var choosingPrivateRecipient = false
    @State private var recipientSearch = ""

    #if os(iOS)
    @State private var choosingConversation = false
    @State private var conversationSearch = ""
    @State private var startPrivateAfterDismiss = false
    let scrollPositions: ChatScrollPositions
    @Environment(\.isEnabled) private var enabled
    @Environment(\.verticalSizeClass) private var heightClass
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    #endif

    private func readingPosition(_ scope: ChatConversation, account: ChatAccount) -> Binding<UUID?>? {
        #if os(iOS)
        return scrollPositions.position(for: scope, account: account)
        #else
        return nil
        #endif
    }

    private var shortLayout: Bool {
        #if os(iOS)
        return heightClass == .compact
        #else
        return false
        #endif
    }

    private var scope: ChatConversation? {
        if let selection, selection == .server || model.chat.threads[selection] != nil { return selection }
        return model.currentRoomID.map { .room(id: $0) }
    }

    private var currentSearchContext: SearchContext? {
        guard let scope, let account = model.chatAccount else { return nil }
        return SearchContext(account: account, conversation: scope)
    }

    private var searching: Bool { searchContext != nil && searchContext == currentSearchContext }

    private func name(_ conversation: ChatConversation) -> String {
        switch conversation {
        case .server: return model.server
        case .room(let id):
            return model.room(id)?.name ?? model.chat[conversation].name ?? "#\(id)"
        case .direct(let uid): return model.chat[conversation].name ?? uid
        }
    }

    private var recipientLabel: LocalizedStringKey {
        guard let scope else { return "Chat destination" }
        let destination = name(scope)
        switch scope {
        case .server: return "To server: \(destination)"
        case .room: return "To room: \(destination)"
        case .direct: return "Private message to \(destination)"
        }
    }

    @ViewBuilder
    private func unavailableActions(_ scope: ChatConversation) -> some View {
        HStack {
            switch scope {
            case .room(let id) where id != model.currentRoomID:
                Text("You’re not in this room.")
                if model.room(id) != nil {
                    Button("View room") { viewRoom(id) }
                }
            case .direct(let uid) where model.connectedSession != nil:
                Text("This member is offline.")
                if LocalContact.validUID(uid) != nil {
                    Button("Write Offline Message") { writeOffline(uid, name(scope)) }
                }
            default:
                Text("This conversation is unavailable for sending.")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private var destinations: some View {
        #if os(iOS)
        if isPad {
            destinationMenu
        } else {
            Button {
                composing = false
                searchFocused = false
                conversationSearch = ""
                choosingConversation = true
            } label: {
                HStack {
                    destinationLabel
                    Image(systemName: "chevron.down").font(.caption)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Chat destination")
            .accessibilityValue(Text("\(Text(recipientLabel)), \(model.unreadChatCount) unread messages"))
        }
        #else
        destinationMenu
        #endif
    }

    private var destinationLabel: some View {
        destinationTitle(Label(recipientLabel, systemImage: "bubble.left.and.bubble.right"),
                         count: model.unreadChatCount)
            .lineLimit(1).truncationMode(.middle)
    }

    #if os(iOS)
    private var conversationPicker: some View {
        let current = model.currentRoomID.map { ChatConversation.room(id: $0) }
        let term = conversationSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinned = [current, ChatConversation.server].compactMap { $0 }.filter {
            let title = $0 == .server ? String(localized: "Server") : String(localized: "Current room")
            return term.isEmpty || name($0).localizedStandardContains(term) || title.localizedStandardContains(term)
        }
        let saved = model.chat.recentConversations(excluding: current, matching: term, name: name)
        let peers = saved.filter {
            if case .direct = $0 { return true }
            return false
        }
        let rooms = saved.filter {
            if case .room = $0 { return true }
            return false
        }
        return NavigationStack {
            List {
                Button("Start Private Chat…", systemImage: "square.and.pencil") {
                    recipientSearch = ""
                    startPrivateAfterDismiss = true
                    choosingConversation = false
                }
                .disabled(model.connectedSession == nil || model.chatAccount == nil)
                if pinned.isEmpty && saved.isEmpty {
                    Text("No matching conversations.").foregroundStyle(.secondary)
                }
                if !pinned.isEmpty {
                    Section { conversationRows(pinned, current: current) }
                }
                if !peers.isEmpty {
                    Section("Private messages") { conversationRows(peers, current: current) }
                }
                if !rooms.isEmpty {
                    Section("Other rooms") { conversationRows(rooms, current: current) }
                }
            }
            .navigationTitle("Conversations")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $conversationSearch, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search conversations")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { choosingConversation = false }
                }
            }
        }
    }

    private func conversationRows(_ conversations: [ChatConversation], current: ChatConversation?) -> some View {
        ForEach(conversations, id: \.self) { conversation in
            let thread = model.chat[conversation]
            Button {
                selection = conversation == current ? nil : conversation
                choosingConversation = false
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        if conversation == current || conversation == .server {
                            Text(conversation == .server ? String(localized: "Server") : String(localized: "Current room"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text(verbatim: name(conversation)).lineLimit(1)
                        if let line = thread.lines.last {
                            Text(verbatim: line.sender + " · " + line.text)
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    if thread.unread > 0 {
                        Text(thread.unread.formatted()).font(.caption.bold())
                            .foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.accentColor, in: Capsule())
                    }
                    if conversation == scope {
                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                    }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(conversation == scope ? .isSelected : [])
        }
    }
    #endif

    private var destinationMenu: some View {
        let currentRoom = model.currentRoomID.map { ChatConversation.room(id: $0) }
        let saved = model.chat.threads.keys.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        let rooms = saved.filter {
            if case .room = $0 { return $0 != currentRoom }
            return false
        }
        let peers = saved.filter {
            if case .direct = $0 { return true }
            return false
        }
        return Menu {
            Button { selection = nil } label: {
                destinationTitle(Text("Current room"), conversation: currentRoom)
            }
            Button { selection = .server } label: {
                destinationTitle(Text("Server"), conversation: .server)
            }
            if !rooms.isEmpty {
                Section("Room history") { conversationButtons(rooms) }
            }
            if !peers.isEmpty {
                Section("Private messages") { conversationButtons(peers) }
            }
            Section {
                Button("Start Private Chat…", systemImage: "square.and.pencil") {
                    recipientSearch = ""
                    choosingPrivateRecipient = true
                }
                .disabled(model.connectedSession == nil || model.chatAccount == nil)
            }
        } label: {
            destinationLabel
        }
        .accessibilityLabel("Chat destination")
        .accessibilityValue(Text("\(Text(recipientLabel)), \(model.unreadChatCount) unread messages"))
    }

    private var privateRecipientPicker: some View {
        let recipients = model.privateChatRecipients
        let query = recipientSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? recipients : recipients.filter { $0.name.localizedStandardContains(query) }
        return NavigationStack {
            List {
                if matches.isEmpty {
                    Text(recipients.isEmpty ? "No online members available for private chat." : "No matching members.")
                        .foregroundStyle(.secondary)
                }
                ForEach(matches, id: \.clientId) { member in
                    Button {
                        guard let uid = member.uid, model.canSendChat(.direct(uid: uid)),
                              let conversation = model.openPrivateChat(member) else { return }
                        selection = conversation
                        choosingPrivateRecipient = false
                    } label: {
                        Text(verbatim: member.name)
                    }
                }
            }
            .searchable(text: $recipientSearch, prompt: "Search members")
            .navigationTitle("Start Private Chat…")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { choosingPrivateRecipient = false }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 320)
        #endif
    }

    private func conversationButtons(_ conversations: [ChatConversation]) -> some View {
        ForEach(conversations, id: \.self) { conversation in
            Button { selection = conversation } label: {
                destinationTitle(Text(verbatim: name(conversation)), conversation: conversation)
            }
        }
    }

    private func destinationTitle(_ title: Text, conversation: ChatConversation?) -> some View {
        let count = conversation.map { model.chat[$0].unread } ?? 0
        let label = count > 0 ? Text("\(title) (\(count))") : title
        return Group {
            if scope == conversation { Label { label } icon: { Image(systemName: "checkmark") } }
            else { label }
        }
        .accessibilityAddTraits(scope == conversation ? .isSelected : [])
    }

    private func destinationTitle(_ label: some View, count: Int) -> some View {
        HStack {
            label
            if count > 0 { Text(count.formatted()).monospacedDigit() }
        }
    }

    private var searchButton: some View {
        let title: LocalizedStringKey = searching ? "Close search" : "Search messages"
        return Button {
            if searching {
                closeSearch()
            } else if let context = currentSearchContext {
                model.setChatReading(context.conversation, account: context.account, reading: false)
                composing = false
                searchContext = context
            }
        } label: {
            Label(title, systemImage: searching ? "xmark.circle.fill" : "magnifyingglass")
                .labelStyle(.iconOnly)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.borderless)
        #if os(macOS)
        .help(Text(title))
        .controlSize(.large)
        #else
        .keyboardShortcut(isPad && enabled ? (searching ? .cancelAction : KeyboardShortcut("f", modifiers: [.command, .option])) : nil)
        .hoverEffect(.highlight, isEnabled: isPad)
        #endif
        .accessibilityIdentifier("chat.search")
    }

    private var searchField: some View {
        TextField("Search messages", text: $searchQuery)
            .textFieldStyle(.roundedBorder)
            .focused($searchFocused)
            .onAppear { searchFocused = true }
            .onSubmit { searchFocused = false }
            #if os(macOS)
            .onExitCommand(perform: closeSearch)
            #endif
            .accessibilityIdentifier("chat.searchField")
    }

    private func closeSearch() {
        searchFocused = false
        searchQuery = ""
        searchContext = nil
    }

    private var phoneLayout: Bool {
        #if os(iOS)
        !isPad
        #else
        false
        #endif
    }

    private var readingTranscript: Bool {
        #if os(iOS)
        if phoneLayout && (choosingConversation || choosingPrivateRecipient || startPrivateAfterDismiss) {
            return false
        }
        #endif
        return scenePhase == .active && !searching
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !shortLayout || (phoneLayout && searching) {
                HStack {
                    destinations
                    Spacer(minLength: 0)
                    if currentSearchContext != nil { searchButton }
                }
            }
            if let scope, let account = model.chatAccount {
                let destination = name(scope)
                let canSend = model.canSendChat(scope)
                let thread = model.chat[scope]
                let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                let filtering = searching && !query.isEmpty
                if searching { searchField }
                ZStack {
                    ChatTranscript(lines: thread.lines, unread: thread.unread,
                                   active: readingTranscript,
                                   searching: searching,
                                   position: readingPosition(scope, account: account)) { reading in
                        model.setChatReading(scope, account: account, reading: reading)
                    }
                    .opacity(filtering ? 0 : 1)
                    .allowsHitTesting(!filtering)
                    .accessibilityHidden(filtering)

                    if thread.lines.isEmpty && !filtering {
                        Text("No messages yet").foregroundStyle(.secondary)
                    }
                    if filtering {
                        ChatSearchResults(lines: thread.messages(matching: query))
                            .id(query)
                    }
                }
                .id(scope)
                if !phoneLayout || !searching {
                    if let error = model.chatErrors[scope] { Text(error).font(.caption).foregroundStyle(.red) }
                    HStack {
                        if shortLayout {
                            destinations.frame(maxWidth: 140)
                            searchButton
                        }
                        let draft = Binding(
                            get: { model.chat[scope].draft ?? "" },
                            set: { model.setChatDraft($0, for: scope, account: account) }
                        )
                        Group {
                            if phoneLayout {
                                TextField("Message to \(destination)", text: draft, axis: .vertical)
                                    .lineLimit(1...4)
                            } else {
                                TextField("Message to \(destination)", text: draft)
                                    .onSubmit { if canSend { model.sendChat(scope, account: account) } }
                                    #if os(macOS)
                                    .controlSize(.large)
                                    #endif
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .focused($composing)
                        .id(scope)
                        #if os(iOS)
                        if composing {
                            Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { composing = false }
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                                .accessibilityIdentifier("chat.hideKeyboard")
                        }
                        #endif
                        Button {
                            model.sendChat(scope, account: account)
                            #if os(macOS)
                            composing = true
                            #endif
                        } label: {
                            Label("Send", systemImage: "paperplane.fill")
                                #if os(iOS)
                                .frame(minWidth: isPad ? nil : 44, minHeight: isPad ? nil : 44)
                                .contentShape(Rectangle())
                                #endif
                        }
                            #if os(macOS)
                            .controlSize(.large)
                            .buttonStyle(.borderedProminent)
                            .help("Send")
                            #else
                            .keyboardShortcut(isPad && enabled && composing ? KeyboardShortcut(.return, modifiers: .command) : nil)
                            .hoverEffect(.highlight, isEnabled: isPad)
                            #endif
                            .labelStyle(.iconOnly)
                            .disabled(!canSend || model.chatSending != nil ||
                                      (model.chat[scope].draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text("Message to \(destination)"))
                    if !canSend && !model.reconnecting {
                        unavailableActions(scope)
                    }
                }
            }
        }
        .onChange(of: currentSearchContext) { _, _ in closeSearch() }
        .sheet(isPresented: $choosingPrivateRecipient) { privateRecipientPicker }
        .padding(.horizontal, 12).padding(.vertical, shortLayout ? 2 : 6)
        #if os(iOS)
        .sheet(isPresented: $choosingConversation, onDismiss: {
            if startPrivateAfterDismiss {
                startPrivateAfterDismiss = false
                choosingPrivateRecipient = true
            }
        }) { conversationPicker }
        .frame(maxWidth: isPad ? 800 : nil)
        .toolbar(shortLayout && (composing || searchFocused) ? .hidden : .automatic, for: .navigationBar)
        #endif
    }
}

private struct TranscriptEnd: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct ChatTranscript: View {
    let lines: [ChatState.Entry]
    let unread: Int
    let active: Bool
    let searching: Bool
    var position: Binding<UUID?>? = nil
    let setReading: (Bool) -> Void
    #if os(macOS)
    // Wait for the end marker before marking the conversation read.
    @State private var nearEnd = false

    private var firstUnread: UUID? {
        guard unread > 0 else { return nil }
        // Only incoming messages count, and the history may have been trimmed.
        return lines.lazy.filter { !$0.outgoing }.suffix(unread).first?.id
    }
    #else
    @State private var measuredNearEnd: Bool?
    private var nearEnd: Bool { measuredNearEnd ?? (position?.wrappedValue == nil) }
    #endif
    @Namespace private var viewport

    var body: some View {
        GeometryReader { available in
            ScrollViewReader { proxy in
                ScrollView {
                    #if os(macOS)
                    ChatTranscriptRows(lines: lines, firstUnread: firstUnread)
                    #else
                    ChatTranscriptRows(lines: lines)
                        .scrollTargetLayout(isEnabled: position != nil)
                    #endif
                    Color.clear.frame(height: 1).id("end")
                        .background(GeometryReader { marker in
                            Color.clear.preference(key: TranscriptEnd.self, value: marker.frame(in: .named(viewport)).maxY)
                        })
                }
                #if os(macOS)
                .defaultScrollAnchor(.top)
                #else
                .defaultScrollAnchor(.bottom)
                .modifier(ChatReadingPosition(position: position, nearEnd: nearEnd))
                #endif
                .coordinateSpace(name: viewport)
                .scrollDismissesKeyboard(.interactively)
                .onPreferenceChange(TranscriptEnd.self) { end in
                    #if os(macOS)
                    nearEnd = end <= available.size.height + 24
                    #else
                    measuredNearEnd = end <= available.size.height + 24
                    #endif
                }
                .onChange(of: nearEnd && active, initial: true) { _, reading in setReading(reading) }
                .onDisappear { setReading(false) }
                #if os(macOS)
                .onAppear {
                    if let firstUnread { proxy.scrollTo(firstUnread, anchor: .top) }
                    else { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: lines.last?.id) { _, latest in
                    if !searching, latest != nil, nearEnd { proxy.scrollTo("end", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !nearEnd {
                        Button {
                            proxy.scrollTo("end", anchor: .bottom)
                        } label: {
                            if unread > 0 {
                                Label {
                                    Text("\(Text("New messages")) (\(unread.formatted()))")
                                } icon: {
                                    Image(systemName: "arrow.down")
                                }
                            } else {
                                Label("Jump to Latest Message", systemImage: "arrow.down")
                                    .labelStyle(.iconOnly)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .help("Jump to Latest Message")
                        .padding(8)
                    }
                }
                #else
                .onChange(of: lines.last?.id, initial: true) { old, latest in
                    guard !searching, latest != nil else { return }
                    if old == latest, let saved = position?.wrappedValue, lines.contains(where: { $0.id == saved }) {
                        proxy.scrollTo(saved, anchor: .top)
                    } else if old == nil || old == latest || nearEnd {
                        proxy.scrollTo("end", anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if unread > 0 && !nearEnd {
                        Button("New messages", systemImage: "arrow.down") {
                            proxy.scrollTo("end", anchor: .bottom)
                        }.buttonStyle(.borderedProminent)
                    }
                }
                #endif
            }
        }
    }
}

#if os(iOS)
private struct ChatReadingPosition: ViewModifier {
    let position: Binding<UUID?>?
    let nearEnd: Bool
    @State private var firstVisible: UUID?

    func body(content: Content) -> some View {
        if let position {
            content
                .scrollPosition(id: $firstVisible, anchor: .top)
                .onChange(of: firstVisible) { _, id in
                    if let id, !nearEnd { position.wrappedValue = id }
                }
                .onChange(of: nearEnd) { _, atEnd in
                    position.wrappedValue = atEnd ? nil : firstVisible
                }
        } else {
            content
        }
    }
}
#endif

private struct ChatSearchResults: View {
    let lines: [ChatState.Entry]

    var body: some View {
        if lines.isEmpty {
            Text("No matching messages.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                ChatTranscriptRows(lines: lines)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
        }
    }
}

private struct ChatTranscriptRows: View {
    let lines: [ChatState.Entry]

    #if os(macOS)
    var firstUnread: UUID? = nil
    private let spacing: CGFloat = 5

    private func message(_ line: ChatState.Entry) -> AttributedString {
        var result = AttributedString(line.sender + "  ")
        result.font = Font.body.weight(.semibold)
        result.foregroundColor = line.outgoing ? Color.accentColor : Color.primary
        result.append(ChatMessageText.attributed(line.text))
        return result
    }
    #else
    private let spacing: CGFloat = 8
    #endif

    var body: some View {
        LazyVStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(zip(lines.indices, lines)), id: \.1.id) { index, line in
                if beginsDay(at: index) {
                    Group {
                        if let receivedAt = line.receivedAt { Text(receivedAt, style: .date) }
                        else { Text("Date unknown") }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                }
                #if os(macOS)
                VStack(alignment: .leading, spacing: 5) {
                    if line.id == firstUnread {
                        HStack {
                            Rectangle().frame(height: 1)
                            Text("Unread messages").font(.caption.weight(.medium)).fixedSize()
                            Rectangle().frame(height: 1)
                        }
                        .foregroundStyle(.tint)
                        .accessibilityAddTraits(.isHeader)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let receivedAt = line.receivedAt {
                            Text(receivedAt, style: .time)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize()
                                .help(Text(receivedAt.formatted(date: .abbreviated, time: .standard)))
                        }
                        Text(message(line))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .id(line.id)
                #else
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(verbatim: line.sender)
                        if let receivedAt = line.receivedAt { Text(receivedAt, style: .time) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(ChatMessageText.attributed(line.text)).textSelection(.enabled)
                }
                .id(line.id)
                #endif
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func beginsDay(at index: Int) -> Bool {
        guard index > 0 else { return true }
        switch (lines[index - 1].receivedAt, lines[index].receivedAt) {
        case let (previous?, current?): return !Calendar.current.isDate(previous, inSameDayAs: current)
        case (nil, nil): return false
        default: return true
        }
    }
}
