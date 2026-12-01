import SwiftUI
import UniformTypeIdentifiers

private extension RemoteChannelFile {
    var wireName: Data { Data(name.utf8) }
    var downloadVersion: ChannelDownloadStore.Version { .init(size: size, modifiedAt: modifiedAt) }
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
    @State private var staged: ChannelDownloadStore.Lease?
    @State private var editingName = false
    @State private var confirmingDeletion = false
    @State private var selectedEntry: RemoteChannelFile?
    @State private var newName = ""
    @State private var mutating = false
    @State private var savedDownloads: [Data: ChannelDownloadStore.State] = [:]
    @State private var showsQuota = false
    @State private var quota: ServerFileQuota?
    @State private var quotaError: String?
    @State private var quotaRequest: UUID?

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
                    ForEach(entries, id: \.wireName) { fileRow($0) }
                    if listed && entries.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
                } header: { Text(verbatim: room.name + "  /" + parts.joined(separator: "/")) }
                .disabled(!online)
                Section {
                    DisclosureGroup("Server Transfer Quota", isExpanded: $showsQuota) { quotaRows }
                }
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
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        refresh()
                        if showsQuota { refreshQuota() }
                    }
                        .disabled(job != nil || !online)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 430, minHeight: 320)
        #endif
        .onAppear { if !room.passwordRequired { refresh() } }
        .onChange(of: showsQuota) { _, expanded in
            if expanded { refreshQuota() }
        }
        .onChange(of: online) { _, online in
            if !online {
                editingName = false
                confirmingDeletion = false
                picking = false
                quota = nil
                quotaError = nil
                quotaRequest = nil
            } else if showsQuota {
                refreshQuota()
            }
        }
        .onDisappear {
            job?.cancel()
            job = nil
            mutating = false
            staged = nil
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
            guard isCurrent() else { return }
            do { upload(try result.get()) } catch { self.error = error.localizedDescription }
        }
        .fileMover(isPresented: $exporting, file: staged?.file) { result in
            if isCurrent() {
                do {
                    let destination = try result.get()
                    if let staged, destination.standardizedFileURL != staged.file.standardizedFileURL {
                        try staged.discard()
                    }
                } catch {
                    self.error = error.localizedDescription
                }
            }
            staged = nil
            updateSavedDownloads()
        } onCancellation: { staged = nil }
    }

    private func fileRow(_ item: RemoteChannelFile) -> some View {
        let saved = savedDownloads[item.wireName] ?? .none
        return Button {
            if item.directory {
                parts.append(item.name)
                refresh()
            } else {
                download(item)
            }
        } label: {
            HStack {
                Label {
                    VStack(alignment: .leading) {
                        Text(verbatim: item.name)
                        switch saved {
                        case .none: EmptyView()
                        case .partial: Text("Download Can Be Resumed").font(.caption).foregroundStyle(.secondary)
                        case .complete: Text("Ready to Save").font(.caption).foregroundStyle(.secondary)
                        case .changed: Text("Saved Download Needs Attention").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: item.directory ? "folder" : "arrow.down.doc")
                }
                Spacer()
                if !item.directory {
                    Text(byteCount(item.size)).foregroundStyle(.secondary)
                }
            }
        }
        .disabled(job != nil || staged != nil || !online)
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
            if saved != .none {
                Button("Discard Saved Download", systemImage: "xmark.circle", role: .destructive) {
                    discardDownload(item)
                }
                .disabled(job != nil || staged != nil || !online)
            }
        }
    }

    @ViewBuilder private var quotaRows: some View {
        if let quota {
            LabeledContent("This Month’s Downloads") {
                quotaValue(used: quota.downloadedThisMonth, limit: quota.downloadLimitMib)
            }
            LabeledContent("This Month’s Uploads") {
                quotaValue(used: quota.uploadedThisMonth, limit: quota.uploadLimitMib)
            }
        } else if let quotaError {
            Text(verbatim: quotaError).foregroundStyle(.secondary)
        } else if quotaRequest != nil {
            ProgressView().controlSize(.small)
        } else if !online {
            Text("Reconnecting…").foregroundStyle(.secondary)
        }
    }

    private func quotaValue(used: UInt64, limit: UInt64?) -> some View {
        let usage = byteCount(used)
        return Group {
            if let limit {
                Text("\(usage) of \(limit, format: .number) MiB")
            } else {
                Text("\(usage) used · Unlimited")
            }
        }
        .monospacedDigit()
    }

    private func byteCount(_ size: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
    }

    private func refreshQuota() {
        let snapshot = session.snapshot()
        guard online, isCurrent(), !snapshot.reconnecting, !snapshot.server.isEmpty, quotaRequest == nil else { return }
        let request = UUID()
        quotaRequest = request
        quota = nil
        quotaError = nil
        Task {
            let result = await session.readServerProperties(generation: snapshot.audioGeneration)
            guard quotaRequest == request else { return }
            quotaRequest = nil
            guard isCurrent(), session.snapshot().audioGeneration == snapshot.audioGeneration else { return }
            quota = result.properties?.fileQuota
            quotaError = result.error ?? (quota == nil ? String(localized: "The server did not return a transfer quota.") : nil)
        }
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
            updateSavedDownloads()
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

    private func downloadStore() -> ChannelDownloadStore? {
        let snapshot = session.snapshot()
        guard let serverKey = snapshot.serverKey, !snapshot.identityUid.isEmpty else { return nil }
        return ChannelDownloadStore(server: serverKey, identity: snapshot.identityUid, channel: room.id)
    }

    private func updateSavedDownloads() {
        guard isCurrent(), let store = downloadStore() else { return }
        let states = entries.filter { !$0.directory }.map { item in
            (item.wireName, store.state(for: path(item.name), name: item.name, version: item.downloadVersion))
        }
        savedDownloads = Dictionary(states, uniquingKeysWith: { first, _ in first })
    }

    private func discardDownload(_ item: RemoteChannelFile) {
        guard isCurrent(), let store = downloadStore() else { return }
        do {
            try store.acquire(for: path(item.name), name: item.name).discard()
            updateSavedDownloads()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func download(_ item: RemoteChannelFile) {
        guard let store = downloadStore(), let next = begin() else { return }
        let remote = path(item.name)
        let version = item.downloadVersion
        Task {
            do {
                let transfer = try store.acquire(for: remote, name: item.name)
                switch transfer.state(for: version) {
                case .changed:
                    error = String(localized: "The saved download does not match this file. Discard it to start over.")
                case .complete:
                    staged = transfer
                    exporting = true
                case .partial, .none:
                    try transfer.writeReceipt(for: version, complete: false)
                    let result = await next.downloadResuming(path: remote, destination: transfer.file.path, expectedSize: item.size)
                    if result.error == nil { try transfer.writeReceipt(for: version, complete: true) }
                    guard job === next, isCurrent() else { return }
                    error = result.error
                    if result.error == nil {
                        staged = transfer
                        exporting = true
                    }
                }
            } catch {
                guard job === next, isCurrent() else { return }
                self.error = error.localizedDescription
            }
            job = nil
            updateSavedDownloads()
        }
    }
}
