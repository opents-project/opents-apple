import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit

// A split view can be regular even when its detail column is narrow.
struct AdaptiveManagementResults<Columns: View, Rows: View>: View {
    let minimumWidth: CGFloat
    @ViewBuilder let table: () -> Columns
    @ViewBuilder let list: () -> Rows
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var fits = false

    var body: some View {
        VStack(spacing: 0) {
            if UIDevice.current.userInterfaceIdiom == .pad && sizeClass == .regular && fits && !typeSize.isAccessibilitySize {
                table()
            } else {
                list()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width >= minimumWidth } action: { fits = $0 }
    }
}
#endif

extension View {
    // Keep copied rows in display order, including after a search or a page load.
    func managementCopy<Row: Identifiable>(
        _ rows: [Row], selection: Binding<Set<Row.ID>>, line: @escaping (Row) -> String
    ) -> some View {
        func payload(_ ids: Set<Row.ID>) -> String {
            rows.filter { ids.contains($0.id) }.map(line).joined(separator: "\n")
        }
        return self
            #if os(macOS)
            .copyable(selection.wrappedValue.isEmpty ? [] : [payload(selection.wrappedValue)])
            #endif
            .contextMenu(forSelectionType: Row.ID.self) { ids in
                if !ids.isEmpty {
                    Button("Copy", systemImage: "doc.on.doc") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(payload(ids), forType: .string)
                        #else
                        UIPasteboard.general.string = payload(ids)
                        #endif
                    }
                }
            }
            .onChange(of: rows.map(\.id), initial: true) { _, visibleIDs in
                let retained = selection.wrappedValue.intersection(visibleIDs)
                if retained != selection.wrappedValue { selection.wrappedValue = retained }
            }
    }
}

#if os(macOS)
struct ServerLogWindow: View {
    static let windowID = "server-log"
    @ObservedObject var tabs: ServerTabs
    var inInspector = false
    @Environment(\.openWindow) private var openWindow

    private struct ConnectionID: Hashable {
        let tab: UUID
        let session: ObjectIdentifier
        let generation: UInt64
    }

    var body: some View {
        if inInspector {
            VStack(spacing: 0) {
                HStack {
                    Text("Server log").font(.headline)
                    Spacer()
                    Button("Open in Separate Window", systemImage: "arrow.up.forward.square") {
                        openWindow(id: Self.windowID)
                    }.help("Open in Separate Window")
                    Button("Close", systemImage: "xmark") { tabs.showsServerLog = false }.help("Close")
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).padding(12)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            content
        }
    }

    @ViewBuilder private var content: some View {
        let tab = tabs.selected
        let model = tab.model
        if let session = model.connectedSession {
            let generation = model.generation
            LiveServerLogView(session: session, generation: generation, server: model.server, inInspector: inInspector)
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
    var inInspector = false
    @State private var narrowTable = false
    @State private var selection = Set<Int>()

    var body: some View {
        Group {
            if inInspector {
                VStack(spacing: 0) {
                    inspectorControls
                    logContent
                }
            } else {
                windowContent
                    #if os(macOS)
                    .frame(minWidth: 510, minHeight: 320)
                    .searchable(text: $filter.search, prompt: Text("Search loaded entries"))
                    #endif
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 650 } action: { narrowTable = $0 }
        .onAppear(perform: reload)
        .onDisappear { log.reset(server: nil) }
    }

    private var windowContent: some View {
        VStack(spacing: 0) {
            if !log.denied {
                filters
                Divider()
            }
            logContent
        }
        .navigationTitle("Server log · \(server)")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { refreshButton }
        }
    }

    @ViewBuilder private var logContent: some View {
        if log.denied {
            ContentUnavailableView("Permission denied.", systemImage: "lock", description: denialDetails)
        } else {
            results
        }
    }

    private var refreshButton: some View {
        Button("Refresh", systemImage: "arrow.clockwise", action: reload)
            .disabled(log.pending != nil)
            .help("Refresh")
    }

    private func compactTimestamp(_ timestamp: String) -> String {
        guard let time = timestamp.split(whereSeparator: { $0 == " " || $0 == "T" }).last,
              time.contains(":") else { return timestamp }
        return String(time.prefix(8))
    }

    private var inspectorControls: some View {
        HStack {
            TextField("Search loaded entries", text: $filter.search)
                .textFieldStyle(.roundedBorder)
                .disabled(log.denied)
            Menu {
                filterControls(levels: ServerLogFilter.options(in: log.entries, for: \.level, selection: filter.level),
                               categories: ServerLogFilter.options(in: log.entries, for: \.category, selection: filter.category))
            } label: {
                Label("Log filters", systemImage: filter.isActive
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            #if os(macOS)
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            #endif
            .help("Log filters").disabled(log.denied)
            refreshButton.buttonStyle(.borderless)
        }
        .labelStyle(.iconOnly)
        .padding(10)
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
            logTable(matches)
            #else
            AdaptiveManagementResults(minimumWidth: 500) {
                logTable(matches)
            } list: {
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
            }
            #endif
        }
    }

    @ViewBuilder private func logTable(_ matches: [ServerLogEntry]) -> some View {
        Group {
            #if os(macOS)
            if inInspector {
                List(matches, selection: $selection) { entry in
                    ServerLogRow(entry: entry)
                        .lineLimit(selection.contains(entry.id) ? nil : 3)
                        .tag(entry.id)
                }
                .listStyle(.inset)
            } else {
                columns(matches)
            }
            #else
            columns(matches)
            #endif
        }
        .managementCopy(matches, selection: $selection) { $0.message }
        .overlay {
            if filter.isActive && matches.isEmpty && !log.entries.isEmpty {
                Text("No matching loaded entries.").foregroundStyle(.secondary)
            }
        }
        if showsSelectionDetails, selection.count == 1, let entry = matches.first(where: { selection.contains($0.id) }) {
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
    }

    private var showsSelectionDetails: Bool {
        #if os(macOS)
        !inInspector
        #else
        true
        #endif
    }

    private func columns(_ matches: [ServerLogEntry]) -> some View {
        Table(matches, selection: $selection) {
            TableColumn("Time") { entry in
                let stamp = entry.fields?.timestamp ?? ""
                Text(verbatim: narrowTable ? compactTimestamp(stamp) : stamp)
                    .monospacedDigit().lineLimit(1).help(Text(verbatim: stamp))
            }
            .width(min: 76, ideal: 92, max: 200)
            TableColumn("Level") { entry in Text(verbatim: entry.fields?.level ?? "") }
                .width(min: 54, ideal: 68, max: 95)
            TableColumn("Category") { entry in
                Text(verbatim: entry.fields?.category ?? "").lineLimit(1)
                    .help(Text(verbatim: entry.fields?.category ?? ""))
            }
            .width(min: 58, ideal: 80, max: 150)
            TableColumn("Message") { entry in
                Text(verbatim: entry.fields?.detail ?? entry.message)
                    .lineLimit(1)
                    .help(Text(verbatim: entry.message))
            }
            .width(min: 150)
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
        selection.removeAll()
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
        #if os(iOS)
        .textSelection(.enabled)
        #endif
    }
}
