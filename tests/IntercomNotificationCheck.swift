import Foundation
@testable import OpenTS

private final class HistoryVoice: Voice, @unchecked Sendable {
    var batch: [TalkHistoryClip] = []

    override func takeTalkHistory(finish: Bool) -> [TalkHistoryClip] {
        defer { batch.removeAll() }
        return batch
    }
}

@main
enum IntercomNotificationCheck {
    @MainActor static func main() {
        let suite = "OpenTS.IntercomNotificationCheck.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let kind = ClientNotificationKind.intercom
        defaults.set(true, forKey: ClientNotificationKind.enabledKey)
        precondition(!kind.isEnabled(in: defaults))
        defaults.set(true, forKey: kind.preferenceKey)
        precondition(kind.isEnabled(in: defaults))
        defaults.set(false, forKey: ClientNotificationKind.enabledKey)
        precondition(!kind.isEnabled(in: defaults))

        let voice = HistoryVoice(noHandle: .init())
        let history = TalkGroupHistory(directory: directory, preferences: defaults)
        let clip = TalkHistoryClip(senderUid: "alice", sender: "Alice", timestampMs: 123,
                                   pcm: [1, 2, 3], notPlayedLive: false)
        var silent = clip
        silent.notPlayedLive = true
        voice.batch = [clip, silent, clip]
        precondition(history.collect(from: voice, server: "A", serverKey: "a"))
        precondition(!history.collect(from: voice, server: "A", serverKey: "a"))
        voice.batch = [silent]
        precondition(!history.collect(from: voice, server: "A", serverKey: "a"))
        voice.batch = [clip]
        precondition(!history.collect(from: voice, server: "A", serverKey: "a", isBlocked: { $0 == "alice" }))
        voice.batch = [clip]
        precondition(!history.collect(from: voice, server: "A", serverKey: "a", finish: true))
        history.setLiveMuted(true, uid: "alice", name: "Alice")
        voice.batch = [clip]
        precondition(!history.collect(from: voice, server: "A", serverKey: "a"))
        precondition(history.visibleEntries.count == 7)

        let tabs = ServerTabs(startConnection: { _ in preconditionFailure("Unexpected connection") })
        precondition(!tabs.openNotifiedIntercom(UUID()))
        precondition(!tabs.openNotifiedIntercom(tabs.selected.model.intercomNotificationID))
        precondition(tabs.selected.model.pendingIntercomNavigation == nil)
        print("PASS: intercom preferences, batch draining, mute, block, disconnect and stale notification")
    }
}
