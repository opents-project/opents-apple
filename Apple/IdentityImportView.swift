import SwiftUI
#if os(macOS)
import AppKit
#endif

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
            Form {
                Picker("Connection identity", selection: $selectedUID) {
                    Text("OpenTS default identity").tag(nil as String?)
                    ForEach(knownUIDs, id: \.self) { uid in Text(verbatim: uid).tag(Optional(uid)) }
                }
                Button("Import TS3 identity…", systemImage: "square.and.arrow.down") { choosingFile = true }
                Section {
                    Button("Export Identity Backup…", systemImage: "square.and.arrow.up") { prepareBackup() }
                } footer: {
                    Text("The backup contains your private key. Anyone with the file can connect as you and use your TeamSpeak permissions. Keep it private.")
                        .font(.caption)
                }
                if let message { Text(verbatim: message).textSelection(.enabled) }
                if let error { Text(verbatim: error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle("Identities")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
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
        .frame(minWidth: 440, minHeight: 320)
        #endif
    }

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
