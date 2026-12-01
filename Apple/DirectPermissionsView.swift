import SwiftUI

#if os(macOS)
struct DirectPermissionEditorTarget: Identifiable {
    let id = UUID()
    let session: Session
    let generation: UInt64
    let subject: DirectPermissionTarget
    let name: String

    var scope: PermissionEditorScope {
        switch subject {
        case .client: .member
        case .channel: .channel
        case .channelClient: .channelMember
        }
    }

    var title: LocalizedStringKey {
        switch subject {
        case .client: "Member Permissions"
        case .channel: "Channel Permissions"
        case .channelClient: "Channel Member Permissions"
        }
    }
}

struct DirectPermissionsView: View {
    let target: DirectPermissionEditorTarget
    let isCurrent: () -> Bool

    private enum Change {
        case set(GroupPermission)
        case remove
    }

    @Environment(\.dismiss) private var dismiss
    @State private var baseline: [UInt32: GroupPermission] = [:]
    @State private var changes: [UInt32: Change] = [:]
    @State private var definitions: [UInt32: PermissionDefinition] = [:]
    @State private var loaded = false
    @State private var busy = false
    @State private var readError: String?
    @State private var writeError: String?

    private var editable: [GroupPermission] {
        var rules = baseline
        for (id, change) in changes {
            switch change {
            case .set(let permission): rules[id] = permission
            case .remove: rules[id] = nil
            }
        }
        return Array(rules.values)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: target.name)
                    .font(.headline)
                    .padding(14)
                Divider()
                if loaded {
                    PermissionRuleEditorPane(scope: target.scope, permissions: editable,
                                             definitions: definitions, setPermission: setDraft,
                                             removePermission: removeDraft)
                        .disabled(busy)
                } else if let readError {
                    ContentUnavailableView("Couldn’t Load Permissions", systemImage: "lock",
                                           description: Text(verbatim: readError))
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let writeError {
                    Divider()
                    Text(verbatim: writeError).foregroundStyle(.red).textSelection(.enabled).padding(12)
                }
            }
            .navigationTitle(target.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(busy || !changes.isEmpty)
                }
                ToolbarItem {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                        .disabled(busy || !changes.isEmpty)
                }
                ToolbarItem {
                    Button("Discard") { changes.removeAll(); writeError = nil }
                        .disabled(busy || changes.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { Task { await apply() } }
                        .disabled(busy || changes.isEmpty || !loaded)
                }
            }
        }
        .frame(minWidth: 590, minHeight: 435)
        .task { await refresh() }
        .interactiveDismissDisabled(busy || !changes.isEmpty)
    }

    private func setDraft(_ permission: GroupPermission) {
        if let current = baseline[permission.id], current.value == permission.value,
           current.negated == permission.negated, current.skip == permission.skip {
            changes[permission.id] = nil
        } else {
            changes[permission.id] = .set(permission)
        }
    }

    private func removeDraft(_ id: UInt32) {
        changes[id] = baseline[id] == nil ? nil : .remove
    }

    private func refresh() async {
        guard !busy, isCurrent(), !Task.isCancelled else { return }
        busy = true
        defer { busy = false }
        loaded = false
        readError = nil
        writeError = nil
        let result = await target.session.listDirectPermissions(target: target.subject, generation: target.generation)
        guard isCurrent(), !Task.isCancelled else { return }
        readError = result.error
        guard readError == nil else { return }
        baseline = Dictionary(result.permissions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let catalog = await target.session.permissionCatalog(generation: target.generation)
        guard isCurrent(), !Task.isCancelled else { return }
        definitions = Dictionary(catalog.definitions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        loaded = true
    }

    private func apply() async {
        guard !busy, loaded, isCurrent(), !Task.isCancelled else { return }
        busy = true
        defer { busy = false }
        writeError = nil
        var errors: [String] = []
        for (id, change) in changes.sorted(by: { $0.key < $1.key }) {
            guard isCurrent(), !Task.isCancelled else { return }
            let result: GroupPermissionResponse
            switch change {
            case .set(let permission):
                result = await target.session.setDirectPermission(target: target.subject, permission: permission,
                                                                  generation: target.generation)
            case .remove:
                result = await target.session.removeDirectPermission(target: target.subject, permissionId: id,
                                                                     generation: target.generation)
            }
            guard isCurrent(), !Task.isCancelled else { return }
            if let error = result.error {
                errors.append("#\(id) · \(error)")
            } else {
                switch change {
                case .set(let permission): baseline[id] = permission
                case .remove: baseline[id] = nil
                }
                changes[id] = nil
            }
        }
        writeError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }
}
#endif
