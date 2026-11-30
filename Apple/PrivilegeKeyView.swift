import SwiftUI

struct PrivilegeKeyTarget: Identifiable {
    let session: Session
    let generation: UInt64
    let server: String
    let id = UUID()
}

struct PrivilegeKeyView: View {
    let target: PrivilegeKeyTarget
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var submitting = false
    @State private var applied = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Server", value: target.server)
                if applied {
                    Label("Privilege key accepted.", systemImage: "checkmark.circle.fill")
                } else {
                    SecureField("Privilege Key", text: $key)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .disabled(submitting)
                    if let error { Text(verbatim: error).foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Use Privilege Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(applied ? LocalizedStringKey("Done") : "Cancel") { dismiss() }
                        .disabled(submitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !applied {
                        Button("Use Key") { Task { await submit() } }
                            .disabled(submitting || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .interactiveDismissDisabled(submitting)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 220)
        #endif
    }

    private func submit() async {
        guard !submitting, isCurrent() else { return }
        let submittedKey = key
        key = ""
        submitting = true
        error = nil
        let failure = await target.session.redeemPrivilegeKey(key: submittedKey, generation: target.generation)
        submitting = false
        guard isCurrent() else { return }
        if let failure {
            error = NSLocalizedString(failure, comment: "Privilege key redemption error")
        } else {
            applied = true
        }
    }
}
