import SwiftUI

struct LocalContactsView: View {
    @ObservedObject private var contacts = LocalContacts.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if contacts.entries.isEmpty {
                    Text("No local contacts. Use a member’s menu to add a friend or block them.")
                        .foregroundStyle(.secondary)
                } else {
                    contactSection(.friend, title: "Friends", action: "Remove friend")
                    contactSection(.blocked, title: "Blocked members", action: "Unblock locally")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Local contacts")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 410, minHeight: 300)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    @ViewBuilder private func contactSection(_ kind: LocalContactKind, title: LocalizedStringKey,
                                             action: LocalizedStringKey) -> some View {
        let entries = contacts.entries.values.filter { $0.kind == kind }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if !entries.isEmpty {
            Section {
                ForEach(entries) { contact in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: contact.name.isEmpty ? contact.id : contact.name)
                            if !contact.name.isEmpty {
                                Text(verbatim: contact.id)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 8)
                        Button(action) { contacts.remove(uid: contact.id) }
                            .buttonStyle(.borderless)
                    }
                }
            } header: { Text(title) } footer: {
                if kind == .blocked {
                    Text("Blocking hides incoming private messages and pokes from this identity and mutes its voice on this device.")
                }
            }
        }
    }
}
