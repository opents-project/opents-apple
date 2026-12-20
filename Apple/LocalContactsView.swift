import SwiftUI
#if os(macOS)
import AppKit
#endif

struct LocalContactsView: View {
    @ObservedObject private var contacts = LocalContacts.shared
    @Environment(\.dismiss) private var dismiss

    #if os(macOS)
    @State private var selectedID: LocalContact.ID?

    private var contactList: some View {
        List(selection: $selectedID) {
            contactSection(.friend, title: "Friends", action: "Remove friend")
            contactSection(.blocked, title: "Blocked members", action: "Unblock locally")
        }
        .listStyle(.inset)
        .overlay {
            if contacts.entries.isEmpty {
                ContentUnavailableView("Local contacts", systemImage: "person.2",
                    description: Text("No local contacts. Use a member’s menu to add a friend or block them."))
            }
        }
        .contextMenu(forSelectionType: LocalContact.ID.self) { ids in
            if let id = ids.first, let contact = contacts.entries[id] {
                Button("Copy UID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(id, forType: .string)
                }
                Divider()
                Button(contact.kind == .friend ? LocalizedStringKey("Remove friend") : "Unblock locally") {
                    contacts.remove(uid: id)
                }
            }
        }
        .onCopyCommand {
            guard let selectedID, contacts.entries[selectedID] != nil else { return [] }
            return [NSItemProvider(object: selectedID as NSString)]
        }
        .navigationTitle("Local contacts")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }
    #endif

    var body: some View {
        NavigationStack {
            #if os(macOS)
            contactList
            #else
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
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 410, idealWidth: 500, minHeight: 300, idealHeight: 400)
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
                        #if os(macOS)
                        Image(systemName: kind == .friend ? "person" : "hand.raised")
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                            .accessibilityHidden(true)
                        #endif
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: contact.name.isEmpty ? contact.id : contact.name)
                                #if os(macOS)
                                .lineLimit(1)
                                .help(Text(verbatim: contact.name.isEmpty ? contact.id : contact.name))
                                #endif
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
                    #if os(macOS)
                    .padding(.vertical, 3)
                    .tag(contact.id)
                    #endif
                }
            } header: { Text(title) } footer: {
                if kind == .blocked {
                    Text("Blocking hides incoming private messages and pokes from this identity and mutes its voice on this device.")
                }
            }
        }
    }
}
