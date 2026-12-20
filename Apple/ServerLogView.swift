import SwiftUI

#if os(macOS)
import AppKit

extension View {
    // Keep copied rows in display order, including after a search or a page load.
    func managementCopy<Row: Identifiable>(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, line: @escaping (Row) -> String
    ) -> some View {
        func payload(_ ids: Set<Row.ID>) -> String {
            rows.filter { ids.contains($0.id) }.map(line).joined(separator: "\n")
        }
        return self
            .copyable(selection.wrappedValue.isEmpty ? [] : [payload(selection.wrappedValue)])
            .contextMenu(forSelectionType: Row.ID.self) { ids in
                if !ids.isEmpty {
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(payload(ids), forType: .string)
                    }
                }
            }
            .onChange(of: rows.map(\.id), initial: true) { _, visibleIDs in
                let retained = selection.wrappedValue.intersection(visibleIDs)
                if retained != selection.wrappedValue { selection.wrappedValue = retained }
            }
    }
}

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
    #if os(macOS)
    @State private var selection = Set<Int>()
    #endif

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
        .frame(minWidth: 510, minHeight: 320)
        .searchable(text: $filter.search, prompt: Text("Search loaded entries"))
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
            #if os(iOS)
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search loaded entries", text: $filter.search)
            }
            #endif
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
            #if os(macOS)
            Table(matches, selection: $selection) {
                TableColumn("Time") { entry in
                    Text(verbatim: entry.fields?.timestamp ?? "").monospacedDigit()
                }
                .width(min: 90, ideal: 185)
                TableColumn("Level") { entry in Text(verbatim: entry.fields?.level ?? "") }
                    .width(min: 55, ideal: 80)
                TableColumn("Category") { entry in Text(verbatim: entry.fields?.category ?? "") }
                    .width(min: 65, ideal: 110)
                TableColumn("Message") { entry in
                    Text(verbatim: entry.fields?.detail ?? entry.message)
                        .lineLimit(1)
                        .help(Text(verbatim: entry.message))
                }
                .width(min: 150)
            }
            .managementCopy(matches, selection: $selection) { $0.message }
            .overlay {
                if filter.isActive && matches.isEmpty && !log.entries.isEmpty {
                    Text("No matching loaded entries.").foregroundStyle(.secondary)
                }
            }
            if selection.count == 1, let entry = matches.first(where: { selection.contains($0.id) }) {
                Divider()
                ScrollView {
                    Text(verbatim: entry.message)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 84)
            }
            if !log.finished || log.failed {
                Divider()
                HStack { pageControls }.padding(8)
            }
            #else
            List {
                ForEach(matches) { entry in
                    ServerLogRow(entry: entry)
                }
                if filter.isActive && matches.isEmpty && !log.entries.isEmpty {
                    Text("No matching loaded entries.").foregroundStyle(.secondary)
                }
                pageControls
            }
            .listStyle(.inset)
            #endif
        }
    }

    @ViewBuilder private var pageControls: some View {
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

    private var denialDetails: Text? {
        log.deniedPermission.map { Text("Permission #\(Int($0))") }
    }

    private func reload() {
        #if os(macOS)
        selection.removeAll()
        #endif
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
