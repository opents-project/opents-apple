import SwiftUI

struct MemberPokeTarget: Identifiable {
    let member: MemberSelection
    let uid: String
    let name: String
    let session: Session
    let id = UUID()
}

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
        guard isRecipientAvailable() else {
            error = String(localized: "The recipient is no longer available.")
            return
        }
        sending = true
        error = nil
        let failure = await target.session.sendPoke(clientId: target.member.clientID, uid: target.uid,
                                                    message: message, generation: target.member.generation)
        sending = false
        guard isCurrent() else { return }
        if let failure {
            error = NSLocalizedString(failure, comment: "Poke delivery error")
        } else {
            sent = true
        }
    }
}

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
