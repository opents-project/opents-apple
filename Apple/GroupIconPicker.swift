import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
struct GroupIconPicker: View {
    let session: Session
    let generation: UInt64
    let current: () -> Bool
    let assign: (UInt32) -> Void

    @State private var choosing = false
    @State private var uploading = false
    @State private var error: String?

    var body: some View {
        Button("Choose group icon…", systemImage: "photo") { choosing = true }
            .disabled(uploading)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.image]) { result in
                switch result {
                case .success(let file): upload(file)
                case .failure(let failure): error = failure.localizedDescription
                }
            }
            .alert("Couldn’t upload group icon", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(verbatim: error ?? "") }
    }

    private func upload(_ source: URL) {
        guard current(), !uploading else { return }
        uploading = true
        Task {
            defer { uploading = false }
            do {
                let access = source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                let directory = FileManager.default.temporaryDirectory.appending(path: "OpenTS-Icon-\(UUID())")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                       attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let file = directory.appending(path: "icon.png")
                let bytes = try await Task.detached(priority: .userInitiated) {
                    try ServerImageFile.prepare(source, at: file, maximumPixels: 24)
                    return try Data(contentsOf: file)
                }.value
                guard current() else { return }
                let iconID = ServerImageFile.iconID(bytes)
                let job = session.channelFileJobForGeneration(channel: 0, password: "", generation: generation)
                let result = await job.uploadServerIcon(iconId: iconID, source: file.path)
                guard current() else { return }
                if let failure = result.error {
                    // Reuse an existing icon only if the content matches the requested image.
                    let existing = directory.appending(path: "existing.png")
                    let download = await job.downloadServerIcon(iconId: iconID, destination: existing.path)
                    guard current() else { return }
                    guard download.error == nil, (try? Data(contentsOf: existing)) == bytes else {
                        error = failure
                        return
                    }
                }
                assign(iconID)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
#endif
