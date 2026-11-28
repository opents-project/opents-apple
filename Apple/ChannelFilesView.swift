import SwiftUI
import UniformTypeIdentifiers

private extension RemoteChannelFile {
    var wireName: Data { Data(name.utf8) }
}

struct ChannelFilesView: View {
    let session: Session
    let room: Room
    let online: Bool
    let isCurrent: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var parts: [String] = []
    @State private var entries: [RemoteChannelFile] = []
    @State private var job: ChannelFileJob?
    @State private var error: String?
    @State private var listed = false
    @State private var picking = false
    @State private var exporting = false
    @State private var staged: URL?
    @State private var editingName = false
    @State private var confirmingDeletion = false
    @State private var selectedEntry: RemoteChannelFile?
    @State private var newName = ""
    @State private var mutating = false

    var body: some View {
        NavigationStack {
            List {
                if room.passwordRequired {
                    SecureField("Channel Password", text: $password)
                        .onSubmit { refresh() }
                        .disabled(job != nil || !online)
                }
                Section {
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        selectedEntry = nil
                        newName = ""
                        editingName = true
                    }
                    .disabled(job != nil || !listed)
                    Button("Upload file", systemImage: "square.and.arrow.up") { picking = true }
                        .disabled(job != nil || !listed)
                    if !parts.isEmpty {
                        Button("Parent folder", systemImage: "arrow.up") {
                            parts.removeLast()
                            refresh()
                        }.disabled(job != nil || !online)
                    }
                    ForEach(entries, id: \.wireName) { item in
                        Button {
                            if item.directory {
                                parts.append(item.name)
                                refresh()
                            } else {
                                download(item.name)
                            }
                        } label: {
                            HStack {
                                Label(item.name, systemImage: item.directory ? "folder" : "arrow.down.doc")
                                Spacer()
                                if !item.directory {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: item.size), countStyle: .file))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(job != nil || !online)
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") {
                                selectedEntry = item
                                newName = item.name
                                editingName = true
                            }
                            .disabled(job != nil || !online)
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                selectedEntry = item
                                confirmingDeletion = true
                            }
                            .disabled(job != nil || !online)
                        }
                    }
                    if listed && entries.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
                } header: { Text(verbatim: room.name + "  /" + parts.joined(separator: "/")) }
                .disabled(!online)
                if !online { Text("Reconnecting…").foregroundStyle(.secondary) }
                if let error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
                if let job {
                    HStack {
                        TimelineView(.periodic(from: .now, by: 0.3)) { _ in
                            if let fraction = job.transferredFraction() {
                                ProgressView(value: fraction)
                                Text(fraction, format: .percent.precision(.fractionLength(0)))
                                    .monospacedDigit()
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                        Spacer()
                        if !mutating { Button("Cancel", role: .cancel) { job.cancel() } }
                    }
                }
            }
            .navigationTitle("Channel files")
            .alert(selectedEntry == nil ? String(localized: "New Folder") : String(localized: "Rename"),
                   isPresented: $editingName) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button(selectedEntry == nil ? String(localized: "Create") : String(localized: "Rename")) {
                    saveName()
                }
                .disabled(newName.isEmpty || selectedEntry?.wireName == Data(newName.utf8))
            }
            .alert("Delete Item?", isPresented: $confirmingDeletion, presenting: selectedEntry) { item in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    let remote = path(item.name)
                    mutate { await $0.delete(path: remote) }
                }
            } message: { item in
                if item.directory {
                    Text("Delete “\(item.name)” and its contents?")
                } else {
                    Text("Delete “\(item.name)”?")
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                        .disabled(job != nil || !online)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 430, minHeight: 320)
        #endif
        .onAppear { if !room.passwordRequired { refresh() } }
        .onChange(of: online) { _, online in
            if !online {
                editingName = false
                confirmingDeletion = false
                picking = false
            }
        }
        .onDisappear {
            job?.cancel()
            job = nil
            mutating = false
            clearStage()
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
            guard isCurrent() else { return }
            do { upload(try result.get()) } catch { self.error = error.localizedDescription }
        }
        .fileMover(isPresented: $exporting, file: staged) { result in
            if isCurrent(), case .failure(let failure) = result { error = failure.localizedDescription }
            clearStage()
        } onCancellation: { clearStage() }
    }

    private func clearStage() {
        if let staged { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        staged = nil
    }

    private func path(_ leaf: String? = nil) -> String {
        "/" + (parts + (leaf.map { [$0] } ?? [])).joined(separator: "/")
    }

    private func begin() -> ChannelFileJob? {
        let snapshot = session.snapshot()
        guard online, isCurrent(), job == nil, !snapshot.reconnecting, !snapshot.server.isEmpty else { return nil }
        let next = session.channelFileJobForGeneration(channel: room.id, password: password, generation: snapshot.audioGeneration)
        job = next
        error = nil
        return next
    }

    private func saveName() {
        let name = newName
        if let item = selectedEntry {
            let remote = path(item.name)
            mutate { await $0.rename(path: remote, name: name) }
        } else {
            let parent = path()
            mutate { await $0.createDirectory(parent: parent, name: name) }
        }
    }

    private func mutate(_ apply: @escaping (ChannelFileJob) async -> ChannelFileResult) {
        guard listed, let next = begin() else { return }
        mutating = true
        Task {
            let result = await apply(next)
            guard job === next, isCurrent() else { return }
            job = nil
            mutating = false
            if let failure = result.error {
                error = failure
            } else {
                refresh()
            }
        }
    }

    private func refresh() {
        guard let next = begin() else { return }
        let remote = path()
        entries = []
        listed = false
        Task {
            let result = await next.listFiles(path: remote)
            guard job === next, isCurrent() else { return }
            job = nil
            error = result.error
            listed = error == nil
            entries = result.entries.sorted {
                if $0.directory != $1.directory { return $0.directory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    private func upload(_ url: URL) {
        guard let next = begin() else { return }
        let remote = path(url.lastPathComponent)
        Task {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let result = await next.upload(path: remote, source: url.path)
            guard job === next, isCurrent() else { return }
            job = nil
            if let failure = result.error { error = failure } else { refresh() }
        }
    }

    private func download(_ name: String) {
        guard let next = begin() else { return }
        let remote = path(name)
        Task {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let file = directory.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let result = await next.download(path: remote, destination: file.path)
                if job === next && isCurrent() && result.error == nil {
                    staged = file
                    exporting = true
                } else {
                    try? FileManager.default.removeItem(at: directory)
                }
                guard job === next, isCurrent() else { return }
                error = result.error
            } catch {
                guard job === next, isCurrent() else { return }
                self.error = error.localizedDescription
            }
            job = nil
        }
    }
}
