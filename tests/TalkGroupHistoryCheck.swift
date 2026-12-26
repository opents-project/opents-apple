import Foundation

@main
struct TalkGroupHistoryCheck {
    @MainActor static func main() throws {
        let suite = "OpenTS.TalkGroupHistoryCheck.\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let key = "talkGroupHistory.maximumBytes.v1"
        let choices = TalkGroupHistoryLimit.allCases
        precondition(choices.map(\.rawValue) == [250_000_000, 500_000_000, 1_000_000_000, 2_000_000_000, 5_000_000_000, 0])
        precondition(TalkGroupHistory(directory: directory, preferences: preferences).limit == .gb1)
        for choice in choices.dropLast() {
            preferences.set(choice.rawValue, forKey: key)
            precondition(TalkGroupHistory(directory: directory, preferences: preferences).limit == choice)
        }
        preferences.set(-1, forKey: key)
        let initial = TalkGroupHistory(directory: directory, preferences: preferences)
        precondition(initial.limit == .gb1 && initial.usedStorageBytes == 0)
        initial.setLimit(.unlimited)
        precondition(preferences.object(forKey: key) as? Int == 0)

        let oldID = UUID()
        let oldBytes = 6_000_000_000
        let oldDate = Date(timeIntervalSince1970: 1)
        let index = try PropertyListSerialization.data(fromPropertyList: [[
            "id": oldID.uuidString, "timestamp": oldDate, "outgoing": false, "title": "Old clip",
            "targets": ["Test"], "notPlayedLive": false, "pcmBytes": oldBytes, "peaks": [0.0],
        ]], format: .binary, options: 0)
        let clips = directory.appending(path: "Clips")
        let indexFile = directory.appending(path: "index.plist")
        func indexSize() throws -> Int { try Data(contentsOf: indexFile).count }
        try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        try index.write(to: indexFile)
        let oldFile = clips.appending(path: oldID.uuidString + ".pcm")
        // The synthetic index exercises a limit above 5 GB without writing gigabytes of audio.
        try Data([0, 0]).write(to: oldFile)

        let unlimited = TalkGroupHistory(directory: directory, preferences: preferences)
        precondition(unlimited.limit == .unlimited && unlimited.usedBytes == oldBytes)
        let originalIndexSize = try indexSize()
        precondition(unlimited.usedStorageBytes == originalIndexSize + 2)
        let recent = TalkGroupHistoryEntry(timestamp: oldDate.addingTimeInterval(1), outgoing: false,
                                           title: "Recent clip", targets: ["Test"], notPlayedLive: false,
                                           pcm: Data(repeating: 0, count: 64), senderUID: "alice")
        unlimited.append([recent])
        precondition(unlimited.entries.map(\.id) == [oldID, recent.id])
        precondition(unlimited.usedBytes == oldBytes + 64)
        let appendedIndexSize = try indexSize()
        precondition(unlimited.usedStorageBytes == appendedIndexSize + 2 + 64)
        precondition(FileManager.default.fileExists(atPath: oldFile.path))
        precondition(!unlimited.wouldRemoveEntries(at: .unlimited))
        precondition(unlimited.wouldRemoveEntries(at: .gb5))

        let restored = TalkGroupHistory(directory: directory, preferences: preferences)
        precondition(restored.entries.map(\.id) == [oldID, recent.id])
        restored.setLimit(.gb5)
        precondition(restored.entries.map(\.id) == [recent.id] && restored.usedBytes == 64)
        let reducedIndexSize = try indexSize()
        precondition(restored.usedStorageBytes == reducedIndexSize + 64)
        precondition(!FileManager.default.fileExists(atPath: oldFile.path))
        precondition(!restored.wouldRemoveEntries(at: .mb250))
        precondition(TalkGroupHistory(directory: directory, preferences: preferences).limit == .gb5)
        let failure = TalkGroupHistoryEntry(timestamp: oldDate.addingTimeInterval(2), outgoing: true,
                                            title: "Failed clip", targets: ["Test"], notPlayedLive: false,
                                            pcm: Data(), failedTargets: ["Test"])
        restored.append([failure])
        precondition(restored.visibleCount(after: oldID) == 2)
        precondition(restored.visibleCount(after: recent.id) == 1)
        precondition(restored.visibleCount(after: failure.id) == 0)
        precondition(restored.usedBytes == 64 + 512)
        let failureIndexSize = try indexSize()
        precondition(restored.usedStorageBytes == failureIndexSize + 64)
        // List filtering cannot silence a live stream. Live muting never removes the recording.
        restored.setSender("alice", name: "Alice", included: false)
        precondition(restored.visibleCount(after: recent.id) == 1)
        precondition(restored.visibleEntries.map(\.id) == [failure.id])
        restored.setShowsOwnTransmissions(false)
        precondition(restored.visibleEntries.isEmpty)
        precondition(restored.visibleCount(after: recent.id) == 0)
        let hidden = TalkGroupHistory(directory: directory, preferences: preferences)
        precondition(hidden.visibleEntries.isEmpty && hidden.mutedLiveSenders.isEmpty)
        hidden.setLiveMuted(true, uid: "alice", name: "Alice")
        hidden.clearFilters()
        precondition(hidden.visibleEntries.map(\.id) == [recent.id, failure.id])
        let muted = TalkGroupHistory(directory: directory, preferences: preferences)
        precondition(!muted.isFiltered && muted.visibleEntries.map(\.id) == [recent.id, failure.id])
        precondition(muted.mutedLiveSenders == ["alice": "Alice"])
        muted.setSender("alice", name: "Alice", included: false)
        muted.setLiveMuted(false, uid: "alice", name: "Alice")
        precondition(muted.isFiltered && muted.visibleEntries.map(\.id) == [failure.id])
        muted.setLiveMuted(true, uid: "alice", name: "Alice")
        let next = TalkGroupHistoryEntry(timestamp: oldDate.addingTimeInterval(3), outgoing: false,
                                         title: "Next clip", targets: ["Test"], notPlayedLive: false,
                                         pcm: Data(repeating: 0, count: 64), senderUID: "bob")
        muted.append([next])
        precondition(muted.visibleEntries.map(\.id) == [failure.id, next.id])
        muted.setSender("alice", name: "Alice", included: true)
        precondition(muted.visibleEntries.map(\.id) == [recent.id, failure.id, next.id])
        muted.setSender("bob", name: "Bob", included: false)
        precondition(muted.visibleEntries.map(\.id) == [recent.id, failure.id])
        muted.clear()
        precondition(muted.visibleEntries.isEmpty)
        let cleared = TalkGroupHistory(directory: directory, preferences: preferences)
        precondition(cleared.entries.isEmpty && cleared.mutedLiveSenders == ["alice": "Alice"])
        cleared.unmuteAll()
        precondition(TalkGroupHistory(directory: directory, preferences: preferences).mutedLiveSenders.isEmpty)
        precondition(cleared.usedBytes == 0 && cleared.usedStorageBytes == 0 && !cleared.saveFailed)
        // Start just below the quota and cross it on the second append. The
        // synthetic old clip occupies only two actual bytes on disk.
        var fixture = try PropertyListSerialization.propertyList(from: index, format: nil) as! [[String: Any]]
        fixture[0]["pcmBytes"] = TalkGroupHistoryLimit.mb250.rawValue - 100
        try PropertyListSerialization.data(fromPropertyList: fixture, format: .binary, options: 0).write(to: indexFile)
        try Data([0, 0]).write(to: oldFile)
        preferences.set(TalkGroupHistoryLimit.mb250.rawValue, forKey: key)
        let bounded = TalkGroupHistory(directory: directory, preferences: preferences)
        bounded.append([recent])
        let firstSize = try indexSize()
        precondition(bounded.usedStorageBytes == firstSize + 66)
        bounded.append([next])
        let secondSize = try indexSize()
        precondition(bounded.entries.map(\.id) == [recent.id, next.id])
        precondition(!FileManager.default.fileExists(atPath: oldFile.path))
        precondition(bounded.usedStorageBytes == secondSize + 128)
        print("PASS: default and legacy limits, persisted unlimited retention, downgrade cleanup, live usage, independent history and audio controls")
    }
}
