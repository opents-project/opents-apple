import SwiftUI

#if os(macOS)
struct ServerLogWindow: View {
    static let windowID = "server-log"
    @ObservedObject var tabs: ServerTabs

    private struct ConnectionID: Hashable {
        let tab: UUID
        let session: ObjectIdentifier
        let generation: UInt64
    }

    var body: some View {
        let tab = tabs.selected
        let model = tab.model
        if let session = model.connectedSession {
            let generation = model.generation
            LiveServerLogView(session: session, generation: generation, server: model.server)
                .id(ConnectionID(tab: tab.id, session: ObjectIdentifier(session), generation: generation))
        } else {
            ContentUnavailableView(LocalizedStringKey(model.reconnecting ? "Reconnecting…" : "Disconnected"),
                                   systemImage: "externaldrive.badge.wifi")
        }
    }
}

#endif

struct LiveServerLogView: View {
    let session: Session
    let generation: UInt64
    let server: String
    @State private var log = ServerLogState()
    @State private var filter = ServerLogFilter()

    var body: some View {
        Group {
            if log.denied {
                ContentUnavailableView("Permission denied.", systemImage: "lock", description: denialDetails)
            } else {
                VStack(spacing: 0) {
                    filters
                    Divider()
                    results
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 300)
        #endif
        .navigationTitle("Server log · \(server)")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise", action: reload)
                    .disabled(log.pending != nil)
            }
        }
        .onAppear(perform: reload)
        .onDisappear { log.reset(server: nil) }
    }

    private var filters: some View {
        let levels = ServerLogFilter.options(in: log.entries, for: \.level, selection: filter.level)
        let categories = ServerLogFilter.options(in: log.entries, for: \.category, selection: filter.category)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search loaded entries", text: $filter.search)
            }
            ViewThatFits(in: .horizontal) {
                HStack { filterControls(levels: levels, categories: categories) }.fixedSize()
                VStack(alignment: .leading) { filterControls(levels: levels, categories: categories) }
            }
            .pickerStyle(.menu)
        }
        .padding(10)
    }

    @ViewBuilder private func filterControls(levels: [String], categories: [String]) -> some View {
        Picker("Level", selection: $filter.level) {
            Text("All levels").tag(nil as String?)
            ForEach(levels, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
        }
        .disabled(levels.isEmpty)
        Picker("Category", selection: $filter.category) {
            Text("All categories").tag(nil as String?)
            ForEach(categories, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
        }
        .disabled(categories.isEmpty)
        Button("Clear filters") { filter = ServerLogFilter() }
            .disabled(filter.search.isEmpty && !filter.isActive)
    }

    @ViewBuilder
    private var results: some View {
        let matches = filter.matching(log.entries)
        if log.finished && log.entries.isEmpty {
            ContentUnavailableView("No log entries.", systemImage: "doc.text")
        } else {
            List {
                ForEach(matches) { entry in
                    ServerLogRow(entry: entry)
                }
                if filter.isActive && matches.isEmpty && !log.entries.isEmpty {
                    Text("No matching loaded entries.").foregroundStyle(.secondary)
                }
                if let failure = log.failureMessage {
                    Text(verbatim: failure).foregroundStyle(.red)
                } else if log.failed {
                    Text("Could not read the server log.").foregroundStyle(.red)
                }
                if log.pending != nil {
                    ProgressView().controlSize(.small)
                } else if !log.finished {
                    Button(log.failed ? "Retry" : "Load older entries", action: load)
                }
            }
            .listStyle(.inset)
        }
    }

    private var denialDetails: Text? {
        log.deniedPermission.map { Text("Permission #\(Int($0))") }
    }

    private func reload() {
        log.reset(server: server)
        load()
    }

    private func load() {
        guard let request = log.begin() else { return }
        Task {
            let response = await session.readServerLog(cursor: request.cursor, generation: generation)
            guard log.pending == request else { return }
            switch response {
            case .page(let lines, let olderCursor):
                log.complete(request, with: .page(.live(lines, olderCursor: olderCursor, following: log.entries)))
            case .permissionDenied(let permission):
                SoundPackLibrary.shared.play(.permissionDenied, outputDeviceUID: nil)
                log.complete(request, with: .denied(permission: permission))
            case .failed(let message):
                log.complete(request, with: .failed(message: message))
            }
        }
    }
}

private struct ServerLogRow: View {
    let entry: ServerLogEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fields = entry.fields {
                Text(verbatim: [fields.timestamp, fields.level, fields.category]
                    .filter { !$0.isEmpty }.joined(separator: "  ·  "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(verbatim: fields.detail)
            } else {
                Text(verbatim: entry.message)
            }
        }
        .padding(.vertical, 3)
        .textSelection(.enabled)
    }
}
