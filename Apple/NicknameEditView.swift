import SwiftUI

struct NicknameEditTarget: Identifiable {
    let session: Session
    let generation: UInt64
    let nickname: String
    let id = UUID()
}

struct NicknameEditView: View {
    let target: NicknameEditTarget
    let save: (String) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var nickname: String
    @State private var saving = false
    @State private var failure: String?

    init(target: NicknameEditTarget, save: @escaping (String) async -> String?) {
        self.target = target
        self.save = save
        _nickname = State(initialValue: target.nickname)
    }

    private var trimmedNickname: String { nickname.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !saving && !trimmedNickname.isEmpty && trimmedNickname != target.nickname }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Your nickname", text: $nickname)
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle("Change Nickname")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await update() } }.disabled(!canSave)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 200)
        #endif
    }

    private func update() async {
        guard canSave else { return }
        saving = true
        failure = nil
        let result = await save(trimmedNickname)
        saving = false
        if let result {
            failure = NSLocalizedString(result, comment: "Nickname change error")
        } else {
            dismiss()
        }
    }
}
