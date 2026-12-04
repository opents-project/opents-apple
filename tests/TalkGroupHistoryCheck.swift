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
                                           pcm: Data(repeating: 0, count: 64))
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
        precondition(restored.usedBytes == 64 + 512)
        let failureIndexSize = try indexSize()
        precondition(restored.usedStorageBytes == failureIndexSize + 64)
        restored.clear()
        precondition(restored.usedBytes == 0 && restored.usedStorageBytes == 0 && !restored.saveFailed)
        print("PASS: default and legacy limits, persisted unlimited retention, downgrade cleanup, and live usage")
    }
}
