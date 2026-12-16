import SwiftUI

struct ServerPropertiesTarget: Identifiable {
    let session: Session
    let generation: UInt64
    let id = UUID()
}

struct ServerPropertiesView: View {
    let target: ServerPropertiesTarget
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var baseline: ServerProperties?
    @State private var name = ""
    @State private var welcome = ""
    @State private var maximum = ""
    @State private var busy = false
    @State private var error: String?
    @State private var saved = false

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var maxClients: UInt16? { UInt16(maximum.trimmingCharacters(in: .whitespaces)) }

    private var hasChanges: Bool {
        guard let baseline else { return false }
        return nameChanged(from: baseline) || welcome != baseline.welcomeMessage || maxClients != baseline.maxClients
    }

    var body: some View {
        ServerManagementContent {
            Form {
                if baseline != nil {
                    TextField("Server Name", text: $name)
                    LabeledContent("Maximum clients") {
                        TextField("", text: $maximum)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel(Text("Maximum clients"))
                    }
                    if maxClients == nil {
                        Text("Enter a whole number from 0 to 65,535.").foregroundStyle(.red)
                    }
                    Section("Welcome Message") {
                        TextEditor(text: $welcome)
                            .frame(minHeight: 100)
                            .accessibilityLabel(Text("Welcome Message"))
                    }
                }
                if saved && !hasChanges { Label("Server properties saved.", systemImage: "checkmark.circle") }
                if let error { Text(verbatim: error).foregroundStyle(.red) }
                if busy { ProgressView() }
            }
            .formStyle(.grouped)
            .disabled(busy)
            .navigationTitle("Server Properties")
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(busy)
                }
                #endif
                ToolbarItem {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                        .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { Task { await save() } }
                        .disabled(busy || !hasChanges || trimmedName.isEmpty || maxClients == nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 530, minHeight: 345)
        #endif
        .task { await refresh() }
        .interactiveDismissDisabled(busy)
    }

    private func refresh() async {
        guard !busy, isCurrent() else { return }
        let nameEdited = baseline.map(nameChanged) ?? false
        let welcomeEdited = baseline.map { welcome != $0.welcomeMessage } ?? false
        let maximumEdited = baseline.map { maxClients != $0.maxClients } ?? false
        busy = true
        defer { busy = false }
        error = nil
        saved = false
        let result = await target.session.readServerProperties(generation: target.generation)
        guard isCurrent() else { return }
        if let properties = result.properties {
            baseline = properties
            if !nameEdited { name = properties.name }
            if !welcomeEdited { welcome = properties.welcomeMessage }
            if !maximumEdited { maximum = String(properties.maxClients) }
        }
        if let failure = result.error { showError(failure) }
    }

    private func save() async {
        guard !busy, isCurrent(), hasChanges, let baseline, let maxClients, !trimmedName.isEmpty else { return }
        let patch = ServerPropertyPatch(
            name: nameChanged(from: baseline) ? trimmedName : nil,
            welcomeMessage: welcome != baseline.welcomeMessage ? welcome : nil,
            maxClients: maxClients != baseline.maxClients ? maxClients : nil)
        busy = true
        error = nil
        saved = false
        let failure = await target.session.editServerProperties(patch: patch, generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        if failure == nil {
            self.baseline = ServerProperties(name: patch.name ?? baseline.name, welcomeMessage: welcome, maxClients: maxClients, fileQuota: baseline.fileQuota)
        }
        await refresh()
        guard isCurrent() else { return }
        if let failure {
            showError(failure)
        } else {
            saved = true
        }
    }

    private func nameChanged(from properties: ServerProperties) -> Bool {
        name != properties.name && trimmedName != properties.name
    }

    private func showError(_ failure: String) {
        error = NSLocalizedString(failure, comment: "Virtual server properties error")
    }
}
