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

    var seconds: Int { max(1, (pcmBytes / 2 + TalkGroupHistoryEntry.rate - 1) / TalkGroupHistoryEntry.rate) }

    init(_ entry: TalkGroupHistoryEntry) {
        id = entry.id
        timestamp = entry.timestamp
        outgoing = entry.outgoing
        title = entry.title
        targets = entry.targets
        notPlayedLive = entry.notPlayedLive
        pcmBytes = entry.pcm.count
        peaks = entry.peaks
        senderUID = entry.senderUID
    }
}

@MainActor
final class TalkGroupHistory: ObservableObject {
    static let shared = TalkGroupHistory()
    static let defaultLimit = 1_000_000_000
    static let limits = [250_000_000, 500_000_000, defaultLimit, 2_000_000_000, 5_000_000_000]
    private static let limitKey = "talkGroupHistory.maximumBytes.v1"
    private static let filteredSendersKey = "talkGroupHistory.filteredSenders.v1"
    @Published private(set) var entries: [SavedTalkGroupEntry] = []
    @Published private(set) var playing: UUID?
    @Published private(set) var saveFailed = false
    @Published private(set) var limit: Int
    @Published private(set) var revision = UUID()
    @Published private(set) var filteredSenders: [String: String]
    private let directory: URL
    private let preferences: UserDefaults
    private var player: AVAudioPlayer?
    private var playbackTask: Task<Void, Never>?
    private var index: URL { directory.appending(path: "index.plist") }
    private var legacyFile: URL { directory.appending(path: "history.plist") }
    private var audioDirectory: URL { directory.appending(path: "Clips") }
    private let manager = FileManager.default

    var visibleEntries: [SavedTalkGroupEntry] {
        guard !filteredSenders.isEmpty else { return entries }
        return entries.filter { entry in
            guard !entry.outgoing, let uid = entry.senderUID else { return true }
            return filteredSenders[uid] == nil
        }
    }

    var usedBytes: Int { entries.reduce(0) { $0 + $1.pcmBytes } }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "OpenTS/TalkGroupAudio-v1"),
         preferences: UserDefaults = .standard) {
        self.directory = directory
        self.preferences = preferences
        filteredSenders = (preferences.dictionary(forKey: Self.filteredSendersKey) as? [String: String] ?? [:])
            .filter { !$0.key.isEmpty }
        let saved = preferences.integer(forKey: Self.limitKey)
        limit = Self.limits.contains(saved) ? saved : Self.defaultLimit
        do {
            if manager.fileExists(atPath: index.path) {
                entries = try PropertyListDecoder().decode([SavedTalkGroupEntry].self, from: Data(contentsOf: index))
                if usedBytes > limit { try update(entries, limit: limit) }
                migrateLegacy()
            } else {
                migrateLegacy()
            }
        } catch {
            saveFailed = true
        }
    }

    func setSender(_ uid: String, name: String, included: Bool) {
        guard !uid.isEmpty, (filteredSenders[uid] == nil) != included else { return }
        var updated = filteredSenders
        updated[uid] = included ? nil : name
        if !included, let playing, entries.first(where: { $0.id == playing })?.senderUID == uid { stop() }
        filteredSenders = updated
        preferences.set(updated, forKey: Self.filteredSendersKey)
    }

    func append(_ additions: [TalkGroupHistoryEntry], revision: UUID? = nil) {
        guard !additions.isEmpty, revision == nil || self.revision == revision else { return }
        write(additions)
    }

    func setLimit(_ limit: Int) {
        guard Self.limits.contains(limit), limit != self.limit else { return }
        do {
            try update(entries, limit: limit)
            self.limit = limit
            preferences.set(limit, forKey: Self.limitKey)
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
                for clip in additions where !clip.pcm.isEmpty && seen.insert(clip.id).inserted {
                    let target = url(for: clip.id)
                    try clip.pcm.write(to: target, options: .atomic)
                    files.append(target)
                    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                    updated.append(SavedTalkGroupEntry(clip))
                }
                try update(updated, limit: limit)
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

    private func update(_ updated: [SavedTalkGroupEntry], limit: Int) throws {
        try prepareDirectory()
        let ordered = updated.sorted { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }
        var bytes = 0
        let kept = Array(ordered.reversed().prefix { entry in
            bytes += entry.pcmBytes
            return bytes <= limit
        }.reversed())
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(kept).write(to: index, options: .atomic)
        entries = kept
        saveFailed = false
        let keepIDs = Set(kept.map(\.id))
        if let playing, !keepIDs.contains(playing) { stop() }
        do {
            for file in try manager.contentsOfDirectory(at: audioDirectory, includingPropertiesForKeys: nil)
                where file.pathExtension == "pcm" {
                guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !keepIDs.contains(id) else { continue }
                try manager.removeItem(at: file)
            }
        } catch { saveFailed = true }
    }

    func play(_ entry: SavedTalkGroupEntry) {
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

    func collect(from voice: Voice, server: String, finish: Bool = false) {
        let clips = voice.takeTalkHistory(finish: finish)
        append(clips.map {
            TalkGroupHistoryEntry(timestamp: Date(timeIntervalSince1970: Double($0.timestampMs) / 1000),
                                  outgoing: false, title: $0.sender, targets: [server], notPlayedLive: $0.notPlayedLive,
                                  pcm: TalkGroupHistoryEntry.pack($0.pcm), senderUID: $0.senderUid.isEmpty ? nil : $0.senderUid)
        })
    }
}

struct TalkGroupHistoryView: View {
    @ObservedObject var tabs: ServerTabs
    var onPresentFilters: () -> Void = {}
    @ObservedObject private var history = TalkGroupHistory.shared
    @State private var confirmingClear = false
    @State private var showingSenders = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Talk History").font(.headline)
                Spacer()
                Button {
                    onPresentFilters()
                    showingSenders = true
                } label: {
                    Label("Filter Talk Senders", systemImage: history.filteredSenders.isEmpty
                          ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .labelStyle(.iconOnly)
                Button("Clear History", systemImage: "trash") { confirmingClear = true }
                    .labelStyle(.iconOnly).disabled(history.entries.isEmpty)
            }
            if history.saveFailed { Text("Could not save local talk history").foregroundStyle(.orange) }
            let entries = history.visibleEntries
            if entries.isEmpty {
                Text(history.entries.isEmpty ? "No Talk History" : "No Talks Match the Sender Filter")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, 6)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(entries) { entry in bubble(entry) }
                            Color.clear.frame(height: 1).id("talk-history-bottom")
                        }
                        .padding(.horizontal, 4)
                    }
                    .onAppear { scroll.scrollTo("talk-history-bottom", anchor: .bottom) }
                    .onChange(of: entries.last?.id) { _, _ in
                        scroll.scrollTo("talk-history-bottom", anchor: .bottom)
                    }
                }
            }
        }
        .confirmationDialog("Clear local talk history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { history.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes all saved voice messages from this device and cannot be undone.")
        }
        .sheet(isPresented: $showingSenders) {
            NavigationStack {
                Form {
                    let candidates = senders
                    if candidates.isEmpty {
                        Text("No Talk Senders Yet").foregroundStyle(.secondary)
                    } else {
                        Section {
                            ForEach(candidates) { sender in
                                Toggle(isOn: Binding {
                                    history.filteredSenders[sender.id] == nil
                                } set: { included in
                                    history.setSender(sender.id, name: sender.name, included: included)
                                }) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: sender.name)
                                        if !sender.servers.isEmpty {
                                            Text(verbatim: sender.servers.joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        } footer: {
                            Text("Excluded senders are hidden from live playback and history. Their saved voice messages return when included again.")
                        }
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("Filter Talk Senders")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingSenders = false }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 350, idealWidth: 410, minHeight: 280, idealHeight: 380)
                #endif
            }
        }
        .onDisappear { history.stop() }
    }

    private struct Sender: Identifiable {
        let id: String
        var name: String
        let servers: [String]
    }

    private var senders: [Sender] {
        var matches = history.filteredSenders.mapValues { (name: $0, servers: Set<String>()) }
        for entry in history.entries where !entry.outgoing {
            guard let uid = entry.senderUID else { continue }
            matches[uid, default: (entry.title, [])].name = entry.title
            matches[uid]?.servers.formUnion(entry.targets)
        }
        func add(_ nodes: [ChannelNode], server: String) {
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
            add(tab.model.channels, server: tab.model.server)
        }
        return matches.map { Sender(id: $0.key, name: $0.value.name, servers: $0.value.servers.sorted()) }
            .sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
    }

    private func bubble(_ entry: SavedTalkGroupEntry) -> some View {
        TalkHistoryRow(entry: entry, isPlaying: history.playing == entry.id) {
            history.play(entry)
        }
    }
}

private struct TalkHistoryRow: View {
    let entry: SavedTalkGroupEntry
    let isPlaying: Bool
    let play: () -> Void
    @State private var expanded = false

    private var alignment: HorizontalAlignment { entry.outgoing ? .trailing : .leading }
    private var tint: Color { entry.outgoing ? .accentColor : .secondary }
    private var destinations: String { entry.targets.joined(separator: " · ") }

    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: entry.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(entry.timestamp, style: .time)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize()
            }
            Button(action: play) {
                HStack(spacing: 10) {
                    Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                        .foregroundStyle(tint)
                        .frame(width: 16)
                    HStack(spacing: 2) {
                        ForEach(entry.peaks.indices, id: \.self) { index in
                            Capsule()
                                .frame(height: 2 + sqrt(entry.peaks[index]) * 22)
                        }
                    }
                    .frame(height: 25)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                    Text("\(entry.seconds)s").font(.callout.monospacedDigit())
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "Stop playback" : "Play voice message")
            .accessibilityValue(Text("\(entry.seconds) seconds"))
            if !destinations.isEmpty {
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
            if entry.notPlayedLive {
                Text("Not played live").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 222, alignment: entry.outgoing ? .trailing : .leading)
        .padding(entry.outgoing ? .leading : .trailing, 24)
        .frame(maxWidth: .infinity, alignment: entry.outgoing ? .trailing : .leading)
    }
}

struct TalkGroupHistorySettings: View {
    @ObservedObject private var history = TalkGroupHistory.shared
    @State private var requestedLimit: Int?

    var body: some View {
        Section("Talk History") {
            Picker("Talk history storage limit", selection: Binding {
                history.limit
            } set: { limit in
                if history.usedBytes > limit { requestedLimit = limit }
                else { history.setLimit(limit) }
            }) {
                ForEach(TalkGroupHistory.limits, id: \.self) { limit in
                    Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)).tag(limit)
                }
            }
            Text("Oldest voice messages are removed first when the limit is reached.")
                .font(.footnote).foregroundStyle(.secondary)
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
}
