import SwiftUI
#if os(macOS)
import AppKit
#endif

private enum IdentityAliases {
    static let storageKey = "identityAliases.v1"

    static func saved(from data: Data) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}

struct ConnectionIdentityName: View {
    let uid: String?
    @AppStorage(IdentityAliases.storageKey) private var aliasData = Data()

    var body: some View {
        if let uid {
            let alias = IdentityAliases.saved(from: aliasData)[uid]?.trimmingCharacters(in: .whitespacesAndNewlines)
            Text(verbatim: alias.flatMap { $0.isEmpty ? nil : $0 } ?? uid)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Text(verbatim: uid))
        } else {
            Text("OpenTS default identity")
        }
    }
}

private struct IdentityAliasField: View {
    let uid: String
    @AppStorage(IdentityAliases.storageKey) private var aliasData = Data()
    @State private var original = ""
    @State private var draft = ""

    var body: some View {
        TextField("Identity alias", text: $draft)
            .onAppear {
                original = IdentityAliases.saved(from: aliasData)[uid] ?? ""
                draft = original
            }
            .onSubmit(save)
            .onDisappear(perform: save)
    }

    private func save() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != original else { return }
        var aliases = IdentityAliases.saved(from: aliasData)
        aliases[uid] = name.isEmpty ? nil : name
        if let encoded = try? JSONEncoder().encode(aliases) {
            aliasData = encoded
            original = name
        }
    }
}

struct IdentityImportView: View {
    @Binding var selectedUID: String?
    @State private var knownUIDs: [String] = []
    @State private var choosingFile = false
    #if !os(macOS)
    @State private var exportingBackup = false
    @State private var backup: IdentityBackupDocument?
    #endif
    @State private var message: String?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    private let store = IdentityStore()

    var body: some View {
        NavigationStack {
            content
                .onAppear { refresh() }
                .fileImporter(isPresented: $choosingFile, allowedContentTypes: [IdentityBackupDocument.contentType]) { result in
                    do {
                        let url = try result.get()
                        message = nil
                        error = nil
                        let imported = try store.importFile(url)
                        message = imported.added ? String(localized: "Imported UID: \(imported.uid)") :
                                                   String(localized: "This UID is already saved: \(imported.uid)")
                        refresh()
                        if knownUIDs.contains(imported.uid) { selectedUID = imported.uid }
                    } catch let failure as CocoaError where failure.code == .userCancelled {
                        return
                    } catch { self.error = error.localizedDescription }
                }
                #if !os(macOS)
                .fileExporter(
                    isPresented: $exportingBackup,
                    document: backup,
                    contentTypes: [IdentityBackupDocument.contentType],
                    defaultFilename: "OpenTS-Identity.ini",
                    onCompletion: { result in
                        backup = nil
                        switch result {
                        case .success:
                            message = String(localized: "Identity backup saved.")
                        case .failure:
                            error = String(localized: "Couldn’t save the identity backup.")
                        }
                    },
                    onCancellation: { backup = nil }
                )
                #endif
        }
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 330, idealHeight: 400)
        #endif
    }

    @ViewBuilder private var content: some View {
        #if os(macOS)
        identitySplit
            .navigationTitle("Identities")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        #else
        Form {
            Picker("Connection identity", selection: $selectedUID) {
                Text("OpenTS default identity").tag(nil as String?)
                ForEach(knownUIDs, id: \.self) { uid in ConnectionIdentityName(uid: uid).tag(Optional(uid)) }
            }
            identityDetails
            importButton
            backupSection
        }
        .formStyle(.grouped)
        .navigationTitle("Identities")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        #endif
    }

    private var importButton: some View {
        Button("Import TS3 identity…", systemImage: "square.and.arrow.down") { choosingFile = true }
    }

    @ViewBuilder private var identityDetails: some View {
        if let uid = selectedUID, knownUIDs.contains(uid) {
            IdentityAliasField(uid: uid).id(uid)
            LabeledContent("UID") { Text(verbatim: uid).textSelection(.enabled) }
        }
    }

    @ViewBuilder private var backupSection: some View {
        Section {
            Button("Export Identity Backup…", systemImage: "square.and.arrow.up") { prepareBackup() }
        } footer: {
            Text("The backup contains your private key. Anyone with the file can connect as you and use your TeamSpeak permissions. Keep it private.")
                .font(.caption)
        }
        if let message { Text(verbatim: message).textSelection(.enabled) }
        if let error { Text(verbatim: error).foregroundStyle(.red) }
    }

    #if os(macOS)
    private enum IdentitySelection: Hashable {
        case standard
        case imported(String)
    }

    private var identitySelection: Binding<IdentitySelection?> {
        Binding(
            get: { selectedUID.map(IdentitySelection.imported) ?? .standard },
            set: { selection in
                guard let selection else { return }
                switch selection {
                case .standard: selectedUID = nil
                case .imported(let uid): selectedUID = uid
                }
            }
        )
    }

    private var identitySplit: some View {
        HSplitView {
            List(selection: identitySelection) {
                Section("Connection identity") {
                    Label("OpenTS default identity", systemImage: "person")
                        .tag(IdentitySelection.standard)
                    ForEach(knownUIDs, id: \.self) { uid in
                        Label {
                            ConnectionIdentityName(uid: uid)
                        } icon: {
                            Image(systemName: "person.text.rectangle")
                        }
                        .tag(IdentitySelection.imported(uid))
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    importButton.padding(12)
                }
            }
            .frame(minWidth: 190, idealWidth: 230, maxWidth: 320)
            Form {
                Section {
                    if let uid = selectedUID {
                        if knownUIDs.contains(uid) {
                            identityDetails
                        } else {
                            LabeledContent("UID") { Text(verbatim: uid).textSelection(.enabled) }
                        }
                    } else {
                        Label("OpenTS default identity", systemImage: "person")
                    }
                }
                backupSection
            }
            .formStyle(.grouped)
            .frame(minWidth: 340)
        }
    }
    #endif

    private func refresh() {
        do { knownUIDs = try store.importedUIDs() }
        catch { self.error = error.localizedDescription }
    }

    private func prepareBackup() {
        message = nil
        error = nil
        do {
            let document = IdentityBackupDocument(contents: try store.backup(selectedUID: selectedUID))
            #if os(macOS)
            saveBackup(document)
            #else
            backup = document
            exportingBackup = true
            #endif
        } catch {
            self.error = error.localizedDescription
        }
    }

    #if os(macOS)
    private func saveBackup(_ document: IdentityBackupDocument) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [IdentityBackupDocument.contentType]
        panel.nameFieldStringValue = "OpenTS-Identity.ini"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try document.write(to: url)
            message = String(localized: "Identity backup saved.")
        } catch {
            self.error = String(localized: "Couldn’t save the identity backup.")
        }
    }
    #endif
}
