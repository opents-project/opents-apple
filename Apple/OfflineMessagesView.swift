import SwiftUI

struct OfflineMessagesTarget: Identifiable {
    struct Recipient {
        let uid: String
        let name: String
    }

    let session: Session
    let generation: UInt64
    let account: ChatAccount?
    let id = UUID()
    var recipient: Recipient? = nil
}

private struct OfflineMessageDraft: Equatable {
    var recipient: String
    var subject = ""
    var text = ""

    var canSend: Bool {
        [recipient, subject, text].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

@MainActor @Observable
private final class OfflineMessageDrafts {
    struct Key: Hashable {
        let account: ChatAccount
        let recipient: String?
    }

    static let shared = OfflineMessageDrafts()
    private var drafts: [Key: OfflineMessageDraft] = [:]

    subscript(key: Key) -> OfflineMessageDraft {
        get { drafts[key] ?? OfflineMessageDraft(recipient: key.recipient ?? "") }
        set {
            drafts[key] = newValue == OfflineMessageDraft(recipient: key.recipient ?? "") ? nil : newValue
        }
    }
}

struct OfflineMessagesView: View {
    private enum Page: Hashable {
        case message(UInt32)
        case compose(String?)
    }

    let target: OfflineMessagesTarget
    let recipients: [String: String]
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var path: [Page]
    @State private var messages: [OfflineMessageHeader] = []
    @State private var loaded = false
    @State private var loading = false
    @State private var error: String?
    @State private var sentConfirmation = false

    init(target: OfflineMessagesTarget, recipients: [String: String], isCurrent: @escaping () -> Bool) {
        self.target = target
        self.isCurrent = isCurrent
        if let recipient = target.recipient {
            var knownRecipients = recipients
            knownRecipients[recipient.uid] = recipient.name
            self.recipients = knownRecipients
            _path = State(initialValue: [.compose(recipient.uid)])
        } else {
            self.recipients = recipients
            _path = State(initialValue: [])
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let error {
                    VStack(spacing: 12) {
                        Text(error).foregroundStyle(.secondary)
                        Button("Retry") { Task { await reload() } }
                    }
                    .padding()
                } else if !loaded || loading && messages.isEmpty {
                    ProgressView().accessibilityLabel(Text("Loading offline messages"))
                } else if messages.isEmpty {
                    ContentUnavailableView("No Offline Messages", systemImage: "envelope.open")
                } else {
                    inbox
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Spacer()
                    Button("Write Offline Message", systemImage: "square.and.pencil") {
                        path.append(.compose(nil))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isCurrent() || loading)
                }
                .padding()
                .background(.bar)
            }
            .navigationTitle("Offline Messages")
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .message(let id):
                    if let header = messages.first(where: { $0.id == id }) {
                        OfflineMessageDetail(header: header, sender: senderName(header.senderUid),
                                             request: request, markRead: { markRead(id) },
                                             reply: { path = [.compose(header.senderUid)] },
                                             deleted: { path = []; messages.removeAll { $0.id == id } })
                    }
                case .compose(let uid):
                    OfflineMessageComposer(recipient: uid, account: target.account,
                                           recipients: recipients, request: request) {
                        path = []
                        sentConfirmation = true
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                        .disabled(loading)
                }
            }
            .alert("Offline message sent.", isPresented: $sentConfirmation) {
                Button("OK", role: .cancel) {}
            }
        }
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 390)
        #endif
        .task { await reload() }
    }

    private var inbox: some View {
        List(messages, id: \.id) { message in
            Button {
                path.append(.message(message.id))
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: message.isRead ? "envelope.open" : "envelope.fill")
                        .foregroundStyle(message.isRead ? Color.secondary : Color.accentColor)
                        .accessibilityLabel(Text(message.isRead ? LocalizedStringKey("Read") : LocalizedStringKey("Unread")))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(message.subject)
                            .fontWeight(message.isRead ? .regular : .semibold)
                            .lineLimit(1)
                        Text(senderName(message.senderUid))
                            .foregroundStyle(.secondary)
                            .font(.caption)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(message.date, format: .dateTime.month().day().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func reload() async {
        guard !loading, isCurrent() else { return }
        loading = true
        defer { loading = false; loaded = true }
        let response = await request(.list)
        if case .inbox(let inbox) = response {
            messages = inbox.sorted { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }
            error = nil
        } else {
            error = response.offlineMessageError
        }
    }

    private func senderName(_ uid: String) -> String { recipients[uid] ?? uid }

    private func markRead(_ id: UInt32) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].isRead = true
    }

    private func request(_ action: OfflineMessageAction) async -> OfflineMessageResponse {
        guard isCurrent(), !Task.isCancelled else { return .failed(message: "Connection interrupted") }
        let response = await target.session.offlineMessage(action: action, generation: target.generation)
        // Keep a successful receipt even if reconnecting already closed the composer.
        if case .send = action, case .confirmed = response { return response }
        guard isCurrent(), !Task.isCancelled else { return .failed(message: "Connection interrupted") }
        if case .permissionDenied = response { SoundPackLibrary.shared.play(.permissionDenied, outputDeviceUID: nil) }
        return response
    }
}

private struct OfflineMessageDetail: View {
    let header: OfflineMessageHeader
    let sender: String
    let request: (OfflineMessageAction) async -> OfflineMessageResponse
    let markRead: () -> Void
    let reply: () -> Void
    let deleted: () -> Void

    @State private var message: OfflineMessageBody?
    @State private var error: String?
    @State private var busy = false
    @State private var confirmingDeletion = false

    var body: some View {
        Group {
            if let message {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(message.subject).font(.title2)
                        HStack {
                            Text(sender).fontWeight(.medium)
                            Spacer()
                            Text(header.date, format: .dateTime.year().month().day().hour().minute())
                                .foregroundStyle(.secondary)
                        }
                        if sender != message.senderUid {
                            Text(message.senderUid).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Divider()
                        Text(message.text).frame(maxWidth: .infinity, alignment: .leading)
                        if let error { failure(error) }
                    }
                    .textSelection(.enabled)
                    .padding()
                }
            } else if let error {
                failure(error)
            } else {
                ProgressView().accessibilityLabel(Text("Loading offline message"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Offline Message")
        .safeAreaInset(edge: .bottom) {
            if message != nil {
                HStack {
                    Button("Delete", systemImage: "trash", role: .destructive) { confirmingDeletion = true }
                        .buttonStyle(.bordered)
                    Spacer()
                    Button("Reply", systemImage: "arrowshape.turn.up.left", action: reply)
                        .buttonStyle(.borderedProminent)
                }
                .disabled(busy)
                .padding()
                .background(.bar)
            }
        }
        .alert("Delete this offline message?", isPresented: $confirmingDeletion) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { Task { await delete() } }
        }
        .task { await load() }
    }

    private func failure(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(error).foregroundStyle(.secondary)
            if message == nil {
                Button("Retry") { Task { await load() } }
            } else if !header.isRead {
                Button("Mark as Read") { Task { await updateReadFlag() } }.disabled(busy)
            }
        }
        .padding(.vertical, 4)
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        let response = await request(.read(id: header.id))
        guard case .message(let body) = response else {
            error = response.offlineMessageError
            return
        }
        message = body
        if !header.isRead { await sendReadFlag() }
    }

    private func updateReadFlag() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await sendReadFlag()
    }

    private func sendReadFlag() async {
        let response = await request(.markRead(id: header.id))
        if case .confirmed = response {
            markRead()
            error = nil
        } else {
            error = response.offlineMessageError
        }
    }

    private func delete() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let response = await request(.delete(id: header.id))
        if case .confirmed = response {
            deleted()
        } else {
            error = response.offlineMessageError
        }
    }
}

private struct OfflineMessageComposer: View {
    let recipient: String?
    let account: ChatAccount?
    let recipients: [String: String]
    let request: (OfflineMessageAction) async -> OfflineMessageResponse
    let sent: () -> Void

    @State private var localDraft: OfflineMessageDraft?
    @State private var sending = false
    @State private var error: String?

    private var emptyDraft: OfflineMessageDraft { OfflineMessageDraft(recipient: recipient ?? "") }

    private var draft: Binding<OfflineMessageDraft> {
        guard let account else {
            return Binding(get: { localDraft ?? emptyDraft }, set: { localDraft = $0 })
        }
        let key = OfflineMessageDrafts.Key(account: account, recipient: recipient)
        let drafts = OfflineMessageDrafts.shared
        return Binding(get: { drafts[key] }, set: { drafts[key] = $0 })
    }

    var body: some View {
        let draft = draft
        let value = draft.wrappedValue
        Form {
            Section("Recipient") {
                TextField("TeamSpeak Identity UID", text: draft.recipient)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if let name = recipients[value.recipient.trimmingCharacters(in: .whitespacesAndNewlines)] {
                    Text(name).foregroundStyle(.secondary)
                }
                if !recipients.isEmpty {
                    Menu("Known Recipients") {
                        ForEach(sortedRecipients, id: \.key) { uid, name in
                            Button(name) { draft.wrappedValue.recipient = uid }
                        }
                    }
                }
            }
            Section("Message") {
                TextField("Subject", text: draft.subject)
                TextEditor(text: draft.text)
                    .accessibilityLabel(Text("Message"))
                    .frame(minHeight: 95)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .disabled(sending)
        .navigationTitle("Write Offline Message")
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Send") { Task { await send() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(sending || !value.canSend)
            }
            .padding()
            .background(.bar)
        }
    }

    private var sortedRecipients: [(key: String, value: String)] {
        recipients.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value.localizedStandardCompare($1.value) == .orderedAscending
        }
    }

    private func send() async {
        let draft = draft
        let outgoing = draft.wrappedValue
        guard !sending, outgoing.canSend else { return }
        sending = true
        defer { sending = false }
        let response = await request(.send(recipientUid: outgoing.recipient, subject: outgoing.subject, text: outgoing.text))
        if case .confirmed = response {
            if draft.wrappedValue == outgoing { draft.wrappedValue = emptyDraft }
            sent()
        } else {
            error = response.offlineMessageError
        }
    }
}

private extension OfflineMessageHeader {
    var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }
}

private extension OfflineMessageResponse {
    var offlineMessageError: String {
        switch self {
        case .permissionDenied(let permission):
            if let permission {
                String(localized: "Permission denied (ID: \(String(permission))).")
            } else {
                String(localized: "Permission denied.")
            }
        case .failed(let message):
            NSLocalizedString(message, comment: "Offline message error returned by the core")
        default:
            String(localized: "The server returned an unexpected offline message response.")
        }
    }
}
