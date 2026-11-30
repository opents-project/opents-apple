import SwiftUI

struct MemberComplaintTarget: Identifiable {
    let member: MemberSelection
    let session: Session
    let name: String
    let id = UUID()
}

struct MemberComplaintView: View {
    let target: MemberComplaintTarget
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var reason = ""
    @State private var submitting = false
    @State private var submitted = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Member", value: target.name)
                if submitted {
                    Label("Complaint submitted.", systemImage: "checkmark.circle.fill")
                } else {
                    Section("Complaint Reason") {
                        TextEditor(text: $reason)
                            .accessibilityLabel(Text("Complaint Reason"))
                            .frame(minHeight: 84)
                            .disabled(submitting)
                    }
                    if let error { Text(verbatim: error).foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Report Member")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(submitted ? LocalizedStringKey("Done") : "Cancel") { dismiss() }
                        .disabled(submitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !submitted {
                        Button("Submit Complaint") { Task { await submit() } }
                            .disabled(submitting || reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .interactiveDismissDisabled(submitting)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 260)
        #endif
    }

    private func submit() async {
        guard !submitting, isCurrent() else { return }
        submitting = true
        error = nil
        let member = target.member
        let failure = await target.session.complainAboutMember(clientId: member.clientID, databaseId: member.databaseID,
                                                                message: reason, generation: member.generation)
        submitting = false
        guard isCurrent() else { return }
        if let failure {
            error = NSLocalizedString(failure, comment: "Member complaint error")
        } else {
            reason = ""
            submitted = true
        }
    }
}
