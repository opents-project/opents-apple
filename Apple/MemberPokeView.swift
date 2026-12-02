import SwiftUI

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
                        .disabled(sending)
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
                            .disabled(sending)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sent {
                        Button("Done") { dismiss() }
                    } else {
                        Button("Send") { Task { await send() } }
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
        } else {
            sent = true
        }
    }
}
#endif

struct ClientPokeBanner: View {
    let poke: ClientPoke
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "hand.tap")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Poke from \(poke.sender)").font(.headline)
                if !poke.message.isEmpty {
                    ViewThatFits(in: .vertical) {
                        Text(verbatim: poke.message)
                            .fixedSize(horizontal: false, vertical: true)
                        ScrollView {
                            Text(verbatim: poke.message)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxHeight: 82, alignment: .topLeading)
                    .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
            Button("Dismiss Poke", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }
}
