import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct MemberPokeTarget: Identifiable {
    let member: MemberSelection
    let uid: String
    let name: String
    let session: Session
    let id = UUID()

    func send(_ message: String, recipientAvailable: Bool) async -> String? {
        guard recipientAvailable else { return String(localized: "The recipient is no longer available.") }
        let failure = await session.sendPoke(clientId: member.clientID, uid: uid,
                                             message: message, generation: member.generation)
        return failure.map { NSLocalizedString($0, comment: "Poke delivery error") }
    }
}

#if os(iOS)
struct MemberPokeDialog: ViewModifier {
    @Binding var target: MemberPokeTarget?
    let isCurrent: (MemberPokeTarget) -> Bool
    let isRecipientAvailable: (MemberPokeTarget) -> Bool
    @State private var message = ""
    @State private var showingPrompt = false
    @State private var result: Delivery?

    private enum Delivery {
        case sent
        case failed(String)
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: target?.id) { _, id in
                message = ""
                result = nil
                showingPrompt = id != nil
            }
            .alert(Text("Poke \(target?.name ?? "")"), isPresented: $showingPrompt, presenting: target) { recipient in
                TextField("Poke message (optional)", text: $message)
                Button("Cancel", role: .cancel) { target = nil }
                Button("Send") {
                    let draft = message
                    Task { await send(draft, to: recipient) }
                }
            }
            .alert(resultTitle, isPresented: Binding {
                result != nil
            } set: { visible in
                if !visible { result = nil }
            }, presenting: result) { delivery in
                switch delivery {
                case .sent:
                    Button("Done") { target = nil }
                case .failed:
                    Button("Cancel", role: .cancel) { target = nil }
                    Button("Edit") { showingPrompt = true }
                }
            } message: { delivery in
                if case .failed(let error) = delivery { Text(verbatim: error) }
            }
    }

    private var resultTitle: Text {
        if case .sent = result { return Text("Poke sent.") }
        return Text("Poke")
    }

    private func send(_ draft: String, to recipient: MemberPokeTarget) async {
        guard isCurrent(recipient) else { return }
        let failure = await recipient.send(draft, recipientAvailable: isRecipientAvailable(recipient))
        guard isCurrent(recipient) else { return }
        result = failure.map(Delivery.failed) ?? .sent
    }
}
#else
struct MemberPokeView: View {
    let target: MemberPokeTarget
    let isCurrent: () -> Bool
    let isRecipientAvailable: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @FocusState private var messageFocused: Bool
    @State private var sending = false
    @State private var sent = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if sent {
                    Label("Poke sent.", systemImage: "checkmark.circle")
                } else {
                    TextField("Poke message (optional)", text: $message)
                        .focused($messageFocused)
                        .onAppear { messageFocused = true }
                        .disabled(sending)
                    if sending { ProgressView().controlSize(.small) }
                    if let error {
                        Text(verbatim: error).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Poke \(target.name)")
            .toolbar {
                if !sent {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                            .keyboardShortcut(.cancelAction)
                            .disabled(sending)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sent {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Send") { Task { await send() } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(sending)
                    }
                }
            }
        }
        .interactiveDismissDisabled(sending)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 180)
        #endif
    }

    private func send() async {
        guard !sending, !sent, isCurrent() else { return }
        sending = true
        error = nil
        let failure = await target.send(message, recipientAvailable: isRecipientAvailable())
        sending = false
        guard isCurrent() else { return }
        if let failure {
            error = failure
            messageFocused = true
        } else {
            sent = true
        }
    }
}
#endif

struct PokeOverlay: View {
    @ObservedObject var inbox: PokeInbox
    let wide: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var hoveredID: UUID?
    #endif

    var body: some View {
        ZStack {
            if let poke = inbox.current {
                card(poke)
                    .id(poke.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    #if os(macOS)
                    .onHover { inside in
                        if inside { hoveredID = poke.id }
                        else if hoveredID == poke.id { hoveredID = nil }
                    }
                    .task(id: hoveredID == poke.id ? nil : poke.id) {
                        if hoveredID != poke.id { await collapseAfterDelay(poke) }
                    }
                    #else
                    .task(id: poke.id) { await collapseAfterDelay(poke) }
                    #endif
            }
        }
        .animation(.easeOut(duration: 0.18), value: inbox.current?.id)
    }

    private func collapseAfterDelay(_ poke: PokeReminder) async {
        do { try await Task.sleep(for: .seconds(5)) }
        catch { return }
        guard !Task.isCancelled, inbox.current?.id == poke.id else { return }
        inbox.collapse(poke.id)
    }

    private func card(_ poke: PokeReminder) -> some View {
        HStack(spacing: 4) {
            Button {
                inbox.present(poke.id)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "hand.tap.fill").foregroundStyle(.tint).accessibilityHidden(true)
                    PokeText(poke: poke, preview: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .help("Show all pokes")
            #endif
            .accessibilityHint("Show all pokes")
            .accessibilityIdentifier("poke-preview")
            if poke.canReply {
                Button { inbox.reply(poke.id) } label: {
                    Label("Reply privately", systemImage: "arrowshape.turn.up.left").pokeIcon()
                }
                .buttonStyle(.borderless)
                .help("Reply privately")
                .accessibilityIdentifier("poke-reply")
            }
            PokeDismissButton(inbox: inbox, poke: poke)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, wide ? 10 : 6)
        .frame(maxWidth: wide ? 320 : .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        #if os(iOS)
        .highPriorityGesture(DragGesture(minimumDistance: 12).onEnded { value in
            if -value.translation.height > max(24, abs(value.translation.width)) {
                inbox.collapseAll()
            }
        })
        #endif
        .accessibilityAction(named: "Minimize poke") { inbox.collapseAll() }
        .padding(.horizontal, wide ? 16 : 12)
        .padding(.top, 10)
    }
}

struct PokeCountBadge: View {
    let count: Int

    var body: some View {
        Text(verbatim: count > 99 ? "99+" : count.formatted())
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 3)
            .frame(minWidth: 15, minHeight: 15)
            .background(.red, in: Capsule())
            .fixedSize()
    }
}

struct PokeToolbarButton: View {
    @ObservedObject var inbox: PokeInbox
    let wide: Bool

    private var presented: Binding<Bool> {
        Binding(get: { inbox.presentedID != nil }, set: { if !$0 { inbox.presentedID = nil } })
    }

    var body: some View {
        #if os(iOS)
        if !wide {
            button.sheet(isPresented: presented) {
                NavigationStack {
                    PokeList(inbox: inbox, wide: false)
                        .navigationTitle("Pokes")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Clear All", role: .destructive) { inbox.clear() }
                                    .accessibilityIdentifier("poke-clear")
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { inbox.presentedID = nil }
                            }
                        }
                }
                .presentationDetents([.medium, .large])
            }
        } else {
            popoverButton
        }
        #else
        popoverButton
        #endif
    }

    private var popoverButton: some View {
        button.popover(isPresented: presented) {
            PokeList(inbox: inbox, wide: true)
                .frame(width: 352)
        }
    }

    private var button: some View {
        Button {
            if let latest = inbox.items.last { inbox.present(latest.id) }
        } label: {
            #if os(macOS)
            HStack(spacing: 4) {
                Image(systemName: "hand.tap")
                if !inbox.items.isEmpty {
                    PokeCountBadge(count: inbox.items.count)
                }
            }
            .frame(width: 50, height: 24)
            .contentShape(Rectangle())
            #else
            Image(systemName: "hand.tap")
                .overlay(alignment: .topTrailing) {
                    if !inbox.items.isEmpty {
                        PokeCountBadge(count: inbox.items.count)
                            .offset(x: 9, y: -5)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            #endif
        }
        .help("Show all pokes")
        .accessibilityLabel("Pokes")
        .accessibilityValue(Text(inbox.items.count.formatted()))
        .accessibilityIdentifier("poke-inbox")
    }
}

private struct PokeList: View {
    @ObservedObject var inbox: PokeInbox
    let wide: Bool
    @State private var contentHeight: CGFloat = 300
    #if os(macOS)
    @State private var confirmingClear = false
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if wide {
                HStack {
                    Text("Pokes").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    #if os(macOS)
                    Button("Clear All", role: .destructive) { confirmingClear = true }
                        .confirmationDialog("Clear all pokes?", isPresented: $confirmingClear, titleVisibility: .visible) {
                            Button("Clear All", role: .destructive) { inbox.clear() }
                            Button("Cancel", role: .cancel) {}
                        }
                        .accessibilityIdentifier("poke-clear")
                    #else
                    Button("Clear All") { inbox.clear() }
                        .accessibilityIdentifier("poke-clear")
                    #endif
                }
                .padding()
                Divider()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(inbox.items.reversed()) { poke in
                            row(poke)
                            if poke.id != inbox.items.first?.id { Divider() }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: wide ? min(contentHeight, 400) : nil)
                .onChange(of: inbox.presentedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
            }
        }
    }

    private func row(_ poke: PokeReminder) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                PokeText(poke: poke, preview: false)
                    .textSelection(.enabled)
                if poke.canReply {
                    Button("Reply privately", systemImage: "arrowshape.turn.up.left") {
                        inbox.reply(poke.id)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("poke-reply")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            PokeDismissButton(inbox: inbox, poke: poke)
        }
        .padding(.horizontal)
        .padding(.vertical, 12)
        .background(inbox.highlightedID == poke.id ? Color.accentColor.opacity(0.12) : Color.clear)
        .id(poke.id)
    }
}

private struct PokeText: View {
    let poke: PokeReminder
    let preview: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Poke from \(poke.sender)").font(.headline)
                .lineLimit(preview ? 1 : nil)
            if let server = poke.server {
                Text(verbatim: server).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(preview ? 1 : nil)
            }
            if !poke.message.isEmpty {
                if preview {
                    Text(verbatim: poke.message).lineLimit(2)
                } else {
                    PokeMessage(message: poke.message)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PokeMessage: View {
    let message: String
    @State private var expanded = false
    @State private var fullHeight: CGFloat = 0
    @State private var collapsedHeight: CGFloat = 0

    var body: some View {
        let text = Text(verbatim: message)
        VStack(alignment: .leading, spacing: 4) {
            text.lineLimit(expanded ? nil : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    // Measure both layouts at the row width, including Dynamic Type and explicit newlines.
                    ZStack {
                        text.fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                        text.lineLimit(4).fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { collapsedHeight = $0 }
                    }
                    .hidden()
                    .accessibilityHidden(true)
                }
                .contextMenu {
                    Button("Copy Full Message", systemImage: "doc.on.doc", action: copyMessage)
                }
                .accessibilityAction(named: "Copy Full Message", copyMessage)
            if collapsedHeight > 0 && fullHeight > collapsedHeight {
                Button {
                    expanded.toggle()
                } label: {
                    if expanded { Text("Show Less") } else { Text("Show More") }
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("poke-expand")
            }
        }
    }

    private func copyMessage() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message, forType: .string)
        #else
        UIPasteboard.general.string = message
        #endif
    }
}

private struct PokeDismissButton: View {
    let inbox: PokeInbox
    let poke: PokeReminder

    var body: some View {
        Button { inbox.dismiss(poke.id) } label: {
            Label("Dismiss Poke", systemImage: "xmark").pokeIcon()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Dismiss Poke")
        .accessibilityIdentifier("poke-dismiss")
    }
}

private extension View {
    func pokeIcon() -> some View {
        labelStyle(.iconOnly)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .frame(minWidth: 24, minHeight: 24)
            #endif
            .contentShape(Rectangle())
    }
}
