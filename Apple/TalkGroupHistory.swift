import AVFoundation
import SwiftUI

struct TalkGroupHistoryEntry: Codable, Identifiable {
    var id = UUID()
    let timestamp: Date
    let outgoing: Bool
    let title: String
    let targets: [String]
    let notPlayedLive: Bool
    let pcm: Data
    var senderUID: String? = nil
    var sourceServerKey: String? = nil
    var failedTargets: [String]? = nil

    static let rate = 16_000
    var seconds: Int { max(1, (pcm.count / 2 + Self.rate - 1) / Self.rate) }

    static func pack(_ samples: [Int16]) -> Data {
        samples.withUnsafeBytes { Data($0) }
    }

    var peaks: [Double] {
        let count = pcm.count / 2
        let columns = 19
        guard count > 0 else { return [] }
        return pcm.withUnsafeBytes { bytes in
            (0..<columns).map { column in
                let start = column * count / columns
                let end = (column + 1) * count / columns
                var squared = 0.0
                for i in stride(from: start, to: end, by: max(1, (end - start) / 180)) {
                    let bits = UInt16(bytes[2 * i]) | (UInt16(bytes[2 * i + 1]) << 8)
                    let value = Double(Int16(bitPattern: bits)) / 32_768
                    squared = max(squared, value * value)
                }
                return min(1, sqrt(squared) * 1.5)
            }
        }
    }

    static func wav(_ pcm: Data) -> Data {
        var bytes = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ n: T) {
            var little = n.littleEndian
            Swift.withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        append(UInt32(36 + pcm.count))
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(Self.rate)); append(UInt32(Self.rate * 2)); append(UInt16(2)); append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count)); bytes.append(pcm)
        return bytes
    }
}

struct SavedTalkGroupEntry: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let outgoing: Bool
    let title: String
    let targets: [String]
    let notPlayedLive: Bool
    let pcmBytes: Int
    let peaks: [Double]
    let senderUID: String?
    let sourceServerKey: String?
    let failedTargets: [String]?

    var storageBytes: Int { pcmBytes > 0 ? pcmBytes : 512 }
    var seconds: Int { max(1, (pcmBytes / 2 + TalkGroupHistoryEntry.rate - 1) / TalkGroupHistoryEntry.rate) }

    func displaySource(singleServer: (key: String, name: String)?) -> String {
        guard !outgoing else { return "" }
        guard let singleServer, targets.count == 1, let target = targets.first else {
            return targets.joined(separator: " · ")
        }
        let matches = sourceServerKey.map { $0 == singleServer.key } ?? (target == singleServer.name)
        return matches ? "" : target
    }

    init(_ entry: TalkGroupHistoryEntry) {
        id = entry.id
        timestamp = entry.timestamp
        outgoing = entry.outgoing
        title = entry.title
        targets = entry.targets
        notPlayedLive = entry.notPlayedLive
        pcmBytes = entry.pcm.count
        peaks = entry.peaks
        sourceServerKey = entry.sourceServerKey
        failedTargets = entry.failedTargets
        senderUID = entry.senderUID
    }
}

enum TalkGroupHistoryLimit: Int, CaseIterable {
    case mb250 = 250_000_000
    case mb500 = 500_000_000
    case gb1 = 1_000_000_000
    case gb2 = 2_000_000_000
    case gb5 = 5_000_000_000
    case unlimited = 0

    var maximumBytes: Int? { self == .unlimited ? nil : rawValue }
}

@MainActor
final class TalkGroupHistory: ObservableObject {
    static let shared = TalkGroupHistory()
    private static let limitKey = "talkGroupHistory.maximumBytes.v1"
    private static let filteredSendersKey = "talkGroupHistory.filteredSenders.v1"
    private static let mutedLiveSendersKey = "intercom.mutedLiveSenders.v1"
    private static let hideOwnTransmissionsKey = "talkGroupHistory.hideOwnTransmissions.v1"
    @Published private(set) var entries: [SavedTalkGroupEntry] = [] {
        didSet { filteredEntries = nil }
    }
    @Published private(set) var usedStorageBytes = 0
    @Published private(set) var playing: UUID?
    @Published private(set) var saveFailed = false
    @Published private(set) var limit: TalkGroupHistoryLimit
    @Published private(set) var revision = UUID()
    @Published private(set) var filteredSenders: [String: String] {
        didSet { filteredEntries = nil }
    }
    @Published private(set) var mutedLiveSenders: [String: String]
    @Published private(set) var showsOwnTransmissions: Bool {
        didSet { filteredEntries = nil }
    }
    // Established by the first successful cleanup, valid while this store owns Clips.
    private var measuredAudioBytes: Int?
    private let directory: URL
    private let preferences: UserDefaults
    private var player: AVAudioPlayer?
    private var playbackTask: Task<Void, Never>?
    private var index: URL { directory.appending(path: "index.plist") }
    private var legacyFile: URL { directory.appending(path: "history.plist") }
    private var audioDirectory: URL { directory.appending(path: "Clips") }
    private let manager = FileManager.default

    var isFiltered: Bool { !showsOwnTransmissions || !filteredSenders.isEmpty }

    // Keep only the current projection. Playback and other UI changes do not alter it.
    private var filteredEntries: [SavedTalkGroupEntry]?
    var visibleEntries: [SavedTalkGroupEntry] {
        guard isFiltered else { return entries }
        if let filteredEntries { return filteredEntries }
        let result = entries.filter(isVisible)
        filteredEntries = result
        return result
    }

    // The anchor belongs to the unfiltered history. It can be hidden by
    // a filter or removed by retention without invalidating newer entries.
    func visibleCount(after anchor: UUID) -> Int {
        var count = 0
        for entry in entries.reversed() {
            if entry.id == anchor { break }
            if isVisible(entry) { count += 1 }
        }
        return count
    }

    private func isVisible(_ entry: SavedTalkGroupEntry) -> Bool {
        if entry.outgoing { return showsOwnTransmissions }
        guard let uid = entry.senderUID else { return true }
        return filteredSenders[uid] == nil
    }

    private func stopIfHidden() {
        guard let playing, let entry = entries.first(where: { $0.id == playing }), !isVisible(entry) else { return }
        stop()
    }

    var usedBytes: Int { entries.reduce(0) { $0 + $1.storageBytes } }

    func wouldRemoveEntries(at limit: TalkGroupHistoryLimit) -> Bool {
        guard let maximumBytes = limit.maximumBytes else { return false }
        return usedBytes > maximumBytes
    }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "OpenTS/TalkGroupAudio-v1"),
         preferences: UserDefaults = .standard) {
        self.directory = directory
        self.preferences = preferences
        showsOwnTransmissions = !preferences.bool(forKey: Self.hideOwnTransmissionsKey)
        filteredSenders = (preferences.dictionary(forKey: Self.filteredSendersKey) as? [String: String] ?? [:])
            .filter { !$0.key.isEmpty }
        mutedLiveSenders = (preferences.dictionary(forKey: Self.mutedLiveSendersKey) as? [String: String] ?? [:])
            .filter { !$0.key.isEmpty }
        let saved = preferences.object(forKey: Self.limitKey) as? Int
        limit = saved.flatMap(TalkGroupHistoryLimit.init(rawValue:)) ?? .gb1
        do {
            if manager.fileExists(atPath: index.path) {
                entries = try PropertyListDecoder().decode([SavedTalkGroupEntry].self, from: Data(contentsOf: index))
                if wouldRemoveEntries(at: limit) { try update(entries, limit: limit) }
                migrateLegacy()
            } else {
                migrateLegacy()
            }
        } catch {
            saveFailed = true
        }
        refreshUsedStorage()
    }

    func setSender(_ uid: String, name: String, included: Bool) {
        guard !uid.isEmpty, (filteredSenders[uid] == nil) != included else { return }
        var updated = filteredSenders
        updated[uid] = included ? nil : name
        filteredSenders = updated
        stopIfHidden()
        preferences.set(updated, forKey: Self.filteredSendersKey)
    }

    // Live playback is independent of the list filter and survives clearing history.
    func setLiveMuted(_ muted: Bool, uid: String, name: String) {
        guard !uid.isEmpty, (mutedLiveSenders[uid] != nil) != muted else { return }
        mutedLiveSenders[uid] = muted ? name : nil
        preferences.set(mutedLiveSenders, forKey: Self.mutedLiveSendersKey)
    }

    func unmuteAll() {
        mutedLiveSenders = [:]
        preferences.removeObject(forKey: Self.mutedLiveSendersKey)
    }

    func setShowsOwnTransmissions(_ visible: Bool) {
        guard showsOwnTransmissions != visible else { return }
        showsOwnTransmissions = visible
        stopIfHidden()
        preferences.set(!visible, forKey: Self.hideOwnTransmissionsKey)
    }

    func clearFilters() {
        if !filteredSenders.isEmpty {
            filteredSenders = [:]
            preferences.removeObject(forKey: Self.filteredSendersKey)
        }
        setShowsOwnTransmissions(true)
    }

    func append(_ additions: [TalkGroupHistoryEntry], revision: UUID? = nil) {
        guard !additions.isEmpty, revision == nil || self.revision == revision else { return }
        write(additions)
    }

    func setLimit(_ limit: TalkGroupHistoryLimit) {
        guard limit != self.limit else { return }
        do {
            if wouldRemoveEntries(at: limit) { try update(entries, limit: limit) }
            self.limit = limit
            preferences.set(limit.rawValue, forKey: Self.limitKey)
        } catch { saveFailed = true }
    }

    func clear() {
        stop()
        revision = UUID()
        do {
            try update([], limit: limit)
            if manager.fileExists(atPath: legacyFile.path) { try manager.removeItem(at: legacyFile) }
        } catch { saveFailed = true }
    }

    private func migrateLegacy() {
        guard manager.fileExists(atPath: legacyFile.path) else { return }
        do {
            let data = try Data(contentsOf: legacyFile)
            let previous = try PropertyListDecoder().decode([TalkGroupHistoryEntry].self, from: data)
            write(previous)
            if !saveFailed { try manager.removeItem(at: legacyFile) }
        } catch { saveFailed = true }
    }

    private func url(for id: UUID) -> URL {
        audioDirectory.appending(path: id.uuidString + ".pcm")
    }

    private func write(_ additions: [TalkGroupHistoryEntry]) {
        do {
            try prepareDirectory()
            var seen = Set(entries.map(\.id))
            var updated = entries
            var files: [URL] = []
            do {
                for clip in additions where (!clip.pcm.isEmpty || clip.outgoing && clip.failedTargets?.isEmpty == false)
                    && seen.insert(clip.id).inserted {
                    if !clip.pcm.isEmpty {
                        let target = url(for: clip.id)
                        try clip.pcm.write(to: target, options: .atomic)
                        files.append(target)
                        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                    }
                    updated.append(SavedTalkGroupEntry(clip))
                }
                guard updated.count != entries.count else { return }
                try update(updated, limit: limit, appendedFiles: files)
            } catch {
                for file in files { try? manager.removeItem(at: file) }
                throw error
            }
        } catch { saveFailed = true }
    }

    private func prepareDirectory() throws {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: audioDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func update(_ updated: [SavedTalkGroupEntry], limit: TalkGroupHistoryLimit,
                        appendedFiles: [URL]? = nil) throws {
        try prepareDirectory()
        let ordered = updated.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.id.uuidString < $1.id.uuidString
        }
        let kept: [SavedTalkGroupEntry]
        if let maximumBytes = limit.maximumBytes {
            var remaining = maximumBytes
            kept = Array(ordered.reversed().prefix { entry in
                guard entry.storageBytes <= remaining else { return false }
                remaining -= entry.storageBytes
                return true
            }.reversed())
        } else {
            kept = ordered
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(kept).write(to: index, options: .atomic)
        entries = kept
        saveFailed = false
        let keepIDs = Set(kept.map(\.id))
        if let playing, !keepIDs.contains(playing) { stop() }
        do {
            // Appends can account for both new clips and quota evictions without
            // enumerating the whole directory on every transmission.
            if let appendedFiles, var bytes = measuredAudioBytes {
                for file in appendedFiles { bytes += fileSize(file) }
                for entry in ordered.prefix(ordered.count - kept.count) where entry.pcmBytes > 0 {
                    let file = url(for: entry.id)
                    guard manager.fileExists(atPath: file.path) else { continue }
                    bytes -= fileSize(file)
                    try manager.removeItem(at: file)
                }
                measuredAudioBytes = bytes
                usedStorageBytes = kept.isEmpty ? 0 : bytes + fileSize(index)
                return
            }
            var bytes = 0
            for file in try manager.contentsOfDirectory(at: audioDirectory, includingPropertiesForKeys: [.fileSizeKey])
                where file.pathExtension == "pcm" {
                if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !keepIDs.contains(id) {
                    try manager.removeItem(at: file)
                } else {
                    bytes += fileSize(file)
                }
            }
            measuredAudioBytes = bytes
            usedStorageBytes = kept.isEmpty ? 0 : bytes + fileSize(index)
        } catch {
            measuredAudioBytes = nil
            saveFailed = true
            refreshUsedStorage()
        }
    }

    private func fileSize(_ file: URL) -> Int {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private func refreshUsedStorage() {
        guard !entries.isEmpty else {
            usedStorageBytes = 0
            return
        }
        let clips = (try? manager.contentsOfDirectory(at: audioDirectory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        usedStorageBytes = clips.reduce(fileSize(index)) { total, file in
            total + (file.pathExtension == "pcm" ? fileSize(file) : 0)
        }
    }

    func play(_ entry: SavedTalkGroupEntry) {
        guard entry.pcmBytes > 0, isVisible(entry) else { return }
        if playing == entry.id { stop(); return }
        stop()
        guard let pcm = try? Data(contentsOf: url(for: entry.id)), pcm.count == entry.pcmBytes,
              let player = try? AVAudioPlayer(data: TalkGroupHistoryEntry.wav(pcm)), player.play() else { return }
        self.player = player
        playing = entry.id
        playbackTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard let self, self.playing == entry.id else { return }
                if self.player?.isPlaying != true { self.stop(); return }
            }
        }
    }

    func stop() {
        playbackTask?.cancel()
        playbackTask = nil
        player?.stop()
        player = nil
        playing = nil
    }

    @discardableResult
    func collect(from voice: Voice, server: String, serverKey: String?, finish: Bool = false,
                 isBlocked: (String) -> Bool = { _ in false }) -> Bool {
        let clips = voice.takeTalkHistory(finish: finish)
        append(clips.map {
            TalkGroupHistoryEntry(timestamp: Date(timeIntervalSince1970: Double($0.timestampMs) / 1000),
                                  outgoing: false, title: $0.sender, targets: [server], notPlayedLive: $0.notPlayedLive,
                                  pcm: TalkGroupHistoryEntry.pack($0.pcm), senderUID: $0.senderUid.isEmpty ? nil : $0.senderUid,
                                  sourceServerKey: serverKey)
        })
        return !finish && clips.contains {
            !$0.notPlayedLive && mutedLiveSenders[$0.senderUid] == nil && !isBlocked($0.senderUid)
        }
    }
}

private struct TalkHistoryEnd: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct TalkGroupHistoryView<IntercomChannelActions: View>: View {
    @ObservedObject var tabs: ServerTabs
    let onPresentFilters: () -> Void
    let intercomChannelActions: IntercomChannelActions
    @ObservedObject private var history = TalkGroupHistory.shared
    @State private var nearEnd = true
    @State private var lastSeenTail: UUID?
    @Namespace private var viewport
    @State private var confirmingClear = false
    @State private var showingSenders = false
    @State private var senderSearch = ""
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    #endif

    init(tabs: ServerTabs, onPresentFilters: @escaping () -> Void = {},
         @ViewBuilder intercomChannelActions: () -> IntercomChannelActions = { EmptyView() }) {
        self.tabs = tabs
        self.onPresentFilters = onPresentFilters
        self.intercomChannelActions = intercomChannelActions()
    }

    private var compact: Bool {
        #if os(iOS)
        widthClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        VStack(spacing: compact ? 5 : 8) {
            HStack(spacing: compact ? 2 : nil) {
                Text("Talk History")
                    .font(.headline)
                    .lineLimit(compact ? 1 : nil)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: compact ? 2 : nil)
                intercomChannelActions
                Button {
                    presentSenders()
                } label: {
                    headerActionLabel("Filter Talk Senders", icon: history.isFiltered
                                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .foregroundStyle(history.isFiltered ? Color.accentColor : Color.secondary)
                }
                .accessibilityAddTraits(history.isFiltered ? .isSelected : [])
                Button {
                    onPresentFilters()
                    confirmingClear = true
                } label: {
                    headerActionLabel("Clear History", icon: "trash")
                }
                .disabled(history.entries.isEmpty)
            }
            if !history.mutedLiveSenders.isEmpty {
                Button(action: presentSenders) {
                    Label("Muted intercom senders: \(history.mutedLiveSenders.count)", systemImage: "speaker.slash")
                }
                .buttonStyle(.borderless)
                .font(.callout)
            }
            if history.saveFailed { Text("Could not save local talk history").foregroundStyle(.orange) }
            let entries = history.visibleEntries
            if entries.isEmpty {
                VStack(spacing: 8) {
                    Text(history.entries.isEmpty ? "No Talk History" : "No Talks Match the Sender Filter")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if history.isFiltered { Button("Clear Filters", action: history.clearFilters) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 6)
            } else {
                timeline(entries)
            }
        }
        .confirmationDialog("Clear local talk history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { history.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All \(history.entries.count) saved intercom messages on this device, including hidden ones, will be permanently deleted.")
        }
        .sheet(isPresented: $showingSenders) {
            NavigationStack {
                Form {
                    Section {
                        filterRow(included: history.showsOwnTransmissions, action: {
                            history.setShowsOwnTransmissions(!history.showsOwnTransmissions)
                        }) {
                            Text("Yourself")
                        }
                    } footer: {
                        Text("Checkmarks show messages in history. Speaker buttons control live intercom audio. Hidden and muted messages are still saved.")
                    }
                    if !history.mutedLiveSenders.isEmpty {
                        Button("Unmute All Intercom Senders", action: history.unmuteAll)
                    }
                    let query = senderSearch.trimmingCharacters(in: .whitespacesAndNewlines)
                    let candidates = senders.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
                    if candidates.isEmpty {
                        Text(query.isEmpty ? "No Talk Senders Yet" : "No Matching Talk Senders")
                            .foregroundStyle(.secondary)
                    } else {
                        Section {
                            ForEach(candidates) { sender in
                                senderRow(sender)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                #if os(iOS)
                .searchable(text: $senderSearch, placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "Find a Talk Sender")
                .navigationBarTitleDisplayMode(.inline)
                #else
                .searchable(text: $senderSearch, prompt: "Find a Talk Sender")
                #endif
                .navigationTitle("Filter Talk Senders")
                .toolbar {
                    #if os(macOS)
                    ToolbarItem(placement: .secondaryAction) {
                        Button("Clear Filters", action: history.clearFilters)
                            .disabled(!history.isFiltered)
                    }
                    #else
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Clear Filters", action: history.clearFilters)
                            .disabled(!history.isFiltered)
                    }
                    #endif
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingSenders = false }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 350, idealWidth: 410, minHeight: 280, idealHeight: 380)
                .onExitCommand { showingSenders = false }
                #endif
            }
        }
        .onDisappear { history.stop() }
    }

    private func presentSenders() {
        onPresentFilters()
        senderSearch = ""
        showingSenders = true
    }

    private func timeline(_ entries: [SavedTalkGroupEntry]) -> some View {
        let singleServer = onlyConnectedServer
        return GeometryReader { available in
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: compact ? 7 : 10) {
                        ForEach(entries) { entry in
                            TalkHistoryRow(entry: entry, destinations: entry.displaySource(singleServer: singleServer),
                                           isPlaying: history.playing == entry.id, compact: compact) {
                                history.play(entry)
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    Color.clear.frame(height: 1).id("talk-history-bottom")
                        .background(GeometryReader { marker in
                            Color.clear.preference(key: TalkHistoryEnd.self, value: marker.frame(in: .named(viewport)).maxY)
                        })
                }
                .coordinateSpace(name: viewport)
                .onPreferenceChange(TalkHistoryEnd.self) { end in
                    nearEnd = end <= available.size.height + 24
                    if nearEnd { lastSeenTail = history.entries.last?.id }
                }
                .onAppear {
                    lastSeenTail = history.entries.last?.id
                    scroll.scrollTo("talk-history-bottom", anchor: .bottom)
                }
                // Observe the unfiltered tail so editing a filter never counts as a new message.
                .onChange(of: history.entries.last?.id) { previous, latest in
                    guard nearEnd else { return }
                    lastSeenTail = latest
                    if let previous, history.visibleCount(after: previous) > 0 {
                        scroll.scrollTo("talk-history-bottom", anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !nearEnd, let lastSeenTail {
                        let count = history.visibleCount(after: lastSeenTail)
                        if count > 0 {
                            Button("New Intercom Messages (\(count))", systemImage: "arrow.down") {
                                scroll.scrollTo("talk-history-bottom", anchor: .bottom)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
    }

    private func senderRow(_ sender: Sender) -> some View {
        let included = history.filteredSenders[sender.id] == nil
        let muted = history.mutedLiveSenders[sender.id] != nil
        return HStack(spacing: 12) {
            filterRow(included: included, action: {
                history.setSender(sender.id, name: sender.name, included: !included)
            }) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: sender.name)
                    if !sender.servers.isEmpty {
                        Text(verbatim: sender.servers.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            Button {
                history.setLiveMuted(!muted, uid: sender.id, name: sender.name)
            } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2")
                    .foregroundStyle(muted ? Color.orange : Color.secondary)
                    #if os(iOS)
                    .frame(width: 44, height: 44)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(muted ? Text("Unmute Live Intercom") : Text("Mute Live Intercom"))
            .accessibilityLabel(muted ? Text("Unmute Live Intercom") : Text("Mute Live Intercom"))
            .accessibilityValue(Text(verbatim: sender.name))
        }
    }

    private func headerActionLabel(_ title: LocalizedStringKey, icon: String) -> some View {
        Label(title, systemImage: icon)
            .labelStyle(.iconOnly)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            #else
            .help(Text(title))
            #endif
    }

    private func filterRow<Label: View>(included: Bool, action: @escaping () -> Void,
                                        @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            HStack {
                label()
                Spacer(minLength: 8)
                if included {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(included ? .isSelected : [])
    }

    private struct Sender: Identifiable {
        let id: String
        var name: String
        let servers: [String]
    }

    private var senders: [Sender] {
        var matches = history.filteredSenders.merging(history.mutedLiveSenders) { _, live in live }
            .mapValues { (name: $0, servers: Set<String>()) }
        for entry in history.entries where !entry.outgoing {
            guard let uid = entry.senderUID else { continue }
            matches[uid, default: (entry.title, [])].name = entry.title
            matches[uid]?.servers.formUnion(entry.targets)
        }
        func add(_ nodes: [RoomNode], server: String) {
            for node in nodes {
                for member in node.room.memberDetails where !member.isSelf {
                    guard let uid = member.uid, !uid.isEmpty else { continue }
                    matches[uid, default: (member.name, [])].name = member.name
                    matches[uid]?.servers.insert(server)
                }
                if let children = node.children { add(children, server: server) }
            }
        }
        for tab in tabs.entries where tab.model.connectedSession != nil {
            add(tab.model.rooms, server: tab.model.server)
        }
        return matches.map { Sender(id: $0.key, name: $0.value.name, servers: $0.value.servers.sorted()) }
            .sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
    }

    private var onlyConnectedServer: (key: String, name: String)? {
        let models = tabs.entries.map(\.model).filter { $0.connectedSession != nil }
        guard let first = models.first, let key = first.roomTreeServerKey,
              models.allSatisfy({ $0.roomTreeServerKey == key }) else { return nil }
        return (key, first.server)
    }
}

private struct TalkHistoryRow: View {
    let entry: SavedTalkGroupEntry
    let destinations: String
    let isPlaying: Bool
    let compact: Bool
    let play: () -> Void
    @State private var expanded = false

    private var alignment: HorizontalAlignment { entry.outgoing ? .trailing : .leading }
    private var tint: Color { entry.outgoing ? .accentColor : .secondary }

    private var timestamp: Text {
        let calendar = Calendar.current
        if calendar.isDateInToday(entry.timestamp) {
            return Text(entry.timestamp, style: .time)
        }
        let dateAndTime = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
        let format = calendar.isDate(entry.timestamp, equalTo: .now, toGranularity: .year)
            ? dateAndTime : dateAndTime.year()
        return Text(entry.timestamp, format: format)
    }

    var body: some View {
        VStack(alignment: alignment, spacing: compact ? 2 : 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: entry.title)
                    .font((compact ? Font.caption : .callout).weight(.semibold))
                    .lineLimit(1)
                    #if os(macOS)
                    .help(Text(verbatim: entry.title))
                    #endif
                timestamp
                    #if os(macOS)
                    .monospacedDigit()
                    .help(Text(entry.timestamp.formatted(date: .abbreviated, time: .standard)))
                    #endif
                    .font(compact ? .caption2 : .caption).foregroundStyle(.secondary)
                    .fixedSize()
            }
            if entry.pcmBytes > 0 {
                Button(action: play) {
                    HStack(spacing: 10) {
                        Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                            .foregroundStyle(tint)
                            .frame(width: 16)
                        #if os(macOS)
                        HStack(spacing: 2) {
                            ForEach(entry.peaks.indices, id: \.self) { index in
                                Capsule()
                                    .frame(maxWidth: 5)
                                    .frame(height: 3 + sqrt(max(0, min(1, entry.peaks[index]))) * 17)
                            }
                        }
                        .frame(maxWidth: 131, minHeight: 20)
                        .foregroundStyle(isPlaying ? Color.accentColor : tint)
                        .accessibilityHidden(true)
                        #else
                        HStack(spacing: 2) {
                            ForEach(entry.peaks.indices, id: \.self) { index in
                                Capsule()
                                    .frame(height: 2 + sqrt(entry.peaks[index]) * (compact ? 17 : 22))
                            }
                        }
                        .frame(height: compact ? 21 : 25)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                        #endif
                        Text("\(entry.seconds)s").font(.callout.monospacedDigit())
                            #if os(macOS)
                            .fixedSize()
                            #endif
                    }
                    .padding(.horizontal, 12)
                    #if os(macOS)
                    .frame(minHeight: 34)
                    .background((isPlaying ? Color.accentColor : tint).opacity(isPlaying ? 0.2 : 0.1),
                                in: RoundedRectangle(cornerRadius: 8))
                    #else
                    .frame(minHeight: 44)
                    .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 11))
                    #endif
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .help(isPlaying ? Text("Stop playback") : Text("Play voice message"))
                #endif
                .accessibilityLabel(isPlaying ? "Stop playback" : "Play voice message")
                .accessibilityValue(Text("\(entry.seconds) seconds"))
            }
            if !destinations.isEmpty {
                if entry.targets.count > 1 {
                    destinationDisclosure
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: destinations)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                        destinationDisclosure
                    }
                }
            }
            if let failedTargets = entry.failedTargets, !failedTargets.isEmpty {
                Label {
                    let names = failedTargets.joined(separator: " · ")
                    Text(entry.targets.isEmpty
                         ? "Could not send to any target: \(names)"
                         : "Could not send to: \(names)")
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }
            if entry.notPlayedLive {
                Text("Not played live").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 222, alignment: entry.outgoing ? .trailing : .leading)
        .padding(entry.outgoing ? .leading : .trailing, compact ? 14 : 24)
        .frame(maxWidth: .infinity, alignment: entry.outgoing ? .trailing : .leading)
    }

    private var destinationDisclosure: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: destinations)
                    .lineLimit(expanded ? nil : 1)
                    .truncationMode(.middle)
                    .multilineTextAlignment(entry.outgoing ? .trailing : .leading)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .imageScale(.small)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(Text(verbatim: destinations))
        .accessibilityLabel(Text("Targets"))
        .accessibilityValue(Text(verbatim: destinations))
    }
}

struct TalkGroupHistorySettings: View {
    @ObservedObject private var history = TalkGroupHistory.shared
    @State private var requestedLimit: TalkGroupHistoryLimit?

    var body: some View {
        Section("Talk History") {
            Picker("Talk history storage limit", selection: Binding {
                history.limit
            } set: { limit in
                if history.wouldRemoveEntries(at: limit) { requestedLimit = limit }
                else { history.setLimit(limit) }
            }) {
                ForEach(TalkGroupHistoryLimit.allCases, id: \.self) { limit in
                    Group {
                        if let maximumBytes = limit.maximumBytes {
                            Text(verbatim: storageSize(maximumBytes))
                        } else {
                            Text("No Storage Limit")
                        }
                    }
                    .tag(limit)
                }
            }
            LabeledContent("Used Space", value: storageSize(history.usedStorageBytes))
            if history.limit.maximumBytes != nil {
                Text("Oldest voice messages are removed first when the limit is reached.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("Reduce the history storage limit?", isPresented: Binding {
            requestedLimit != nil
        } set: { visible in
            if !visible { requestedLimit = nil }
        }, titleVisibility: .visible) {
            Button("Reduce Limit", role: .destructive) {
                if let requestedLimit { history.setLimit(requestedLimit) }
                requestedLimit = nil
            }
            Button("Cancel", role: .cancel) { requestedLimit = nil }
        } message: {
            Text("Reducing the limit removes the oldest saved voice messages first.")
        }
    }

    private func storageSize(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
