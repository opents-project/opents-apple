import SwiftUI

struct ChatView: View {
    @ObservedObject var model: ServerModel
    @Binding var selection: ChatConversation?
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var composing: Bool

    #if os(iOS)
    @Environment(\.verticalSizeClass) private var heightClass
    #endif

    private var shortLayout: Bool {
        #if os(iOS)
        return heightClass == .compact
        #else
        return false
        #endif
    }

    private var scope: ChatConversation? {
        if let selection, selection == .server || model.chat.threads[selection] != nil { return selection }
        return model.currentChannel.map { .channel(id: $0) }
    }

    private func name(_ conversation: ChatConversation) -> String {
        switch conversation {
        case .server: return model.server
        case .channel(let id):
            return model.room(id)?.name ?? model.chat[conversation].name ?? "#\(id)"
        case .direct(let uid): return model.chat[conversation].name ?? uid
        }
    }

    private var recipientLabel: LocalizedStringKey {
        guard let scope else { return "Chat destination" }
        let destination = name(scope)
        switch scope {
        case .server: return "To server: \(destination)"
        case .channel: return "To channel: \(destination)"
        case .direct: return "Private message to \(destination)"
        }
    }

    private var destinations: some View {
        let currentChannel = model.currentChannel.map { ChatConversation.channel(id: $0) }
        let saved = model.chat.threads.keys.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        let channels = saved.filter {
            if case .channel = $0 { return $0 != currentChannel }
            return false
        }
        let peers = saved.filter {
            if case .direct = $0 { return true }
            return false
        }
        return Menu {
            Button { selection = nil } label: {
                destinationTitle(Text("Current channel"), conversation: currentChannel)
            }
            Button { selection = .server } label: {
                destinationTitle(Text("Server"), conversation: .server)
            }
            if !channels.isEmpty {
                Section("Channel history") { conversationButtons(channels) }
            }
            if !peers.isEmpty {
                Section("Private messages") { conversationButtons(peers) }
            }
        } label: {
            destinationTitle(Label(recipientLabel, systemImage: "bubble.left.and.bubble.right"),
                             count: model.unreadChatCount)
                .lineLimit(1).truncationMode(.middle)
        }
        .accessibilityLabel("Chat destination")
        .accessibilityValue(Text("\(model.unreadChatCount) unread messages"))
    }

    private func conversationButtons(_ conversations: [ChatConversation]) -> some View {
        ForEach(conversations, id: \.self) { conversation in
            Button { selection = conversation } label: {
                destinationTitle(Text(verbatim: name(conversation)), conversation: conversation)
            }
        }
    }

    private func destinationTitle(_ title: Text, conversation: ChatConversation?) -> Text {
        let count = conversation.map { model.chat[$0].unread } ?? 0
        return count > 0 ? Text("\(title) (\(count))") : title
    }

    private func destinationTitle(_ label: some View, count: Int) -> some View {
        HStack {
            label
            if count > 0 { Text(count.formatted()).monospacedDigit() }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !shortLayout { destinations }
            if let scope, let account = model.chatAccount {
                let destination = name(scope)
                let canSend = model.canSendChat(scope)
                ChatTranscript(lines: model.chat[scope].lines, unread: model.chat[scope].unread,
                               active: scenePhase == .active) { reading in
                    model.setChatReading(scope, account: account, reading: reading)
                }
                .id(scope)
                if let error = model.chatErrors[scope] { Text(error).font(.caption).foregroundStyle(.red) }
                HStack {
                    if shortLayout { destinations.frame(maxWidth: 140) }
                    TextField("Message to \(destination)", text: Binding(
                        get: { model.chat[scope].draft ?? "" },
                        set: { model.setChatDraft($0, for: scope, account: account) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .focused($composing)
                    .onSubmit { model.sendChat(scope, account: account) }
                    .id(scope)
                    #if os(iOS)
                    if composing {
                        Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { composing = false }
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                            .accessibilityIdentifier("chat.hideKeyboard")
                    }
                    #endif
                    Button("Send", systemImage: "paperplane.fill") { model.sendChat(scope, account: account) }
                        .labelStyle(.iconOnly)
                        .disabled(!canSend || model.chatSending != nil ||
                                  (model.chat[scope].draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Message to \(destination)"))
                if !canSend && !model.reconnecting {
                    Text("This conversation is unavailable for sending.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, shortLayout ? 2 : 6)
        #if os(iOS)
        .toolbar(shortLayout && composing ? .hidden : .automatic, for: .navigationBar)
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
    let setReading: (Bool) -> Void
    @State private var nearEnd = true
    @Namespace private var viewport

    var body: some View {
        GeometryReader { available in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(lines) { line in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: line.sender).font(.caption).foregroundStyle(.secondary)
                                Text(ChatMessageText.attributed(line.text)).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("end")
                        .background(GeometryReader { marker in
                            Color.clear.preference(key: TranscriptEnd.self, value: marker.frame(in: .named(viewport)).maxY)
                        })
                }
                .defaultScrollAnchor(.bottom)
                .coordinateSpace(name: viewport)
                .scrollDismissesKeyboard(.interactively)
                .onPreferenceChange(TranscriptEnd.self) { end in
                    nearEnd = end <= available.size.height + 24
                }
                .onChange(of: nearEnd && active, initial: true) { _, reading in setReading(reading) }
                .onDisappear { setReading(false) }
                .onChange(of: lines.last?.id, initial: true) { old, latest in
                    guard latest != nil else { return }
                    if old == nil || nearEnd { proxy.scrollTo("end", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if unread > 0 && !nearEnd {
                        Button("New messages", systemImage: "arrow.down") {
                            proxy.scrollTo("end", anchor: .bottom)
                        }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }
}
