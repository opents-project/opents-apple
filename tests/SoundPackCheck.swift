import AVFoundation
import Combine

@main
enum SoundPackCheck {
    @MainActor static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let suite = "OpenTS.SoundPack.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: IntercomCue.soundPreference)
        defaults.set(false, forKey: RoomSound.disconnected.preferenceKey)
        let library = SoundPackLibrary(defaults: defaults, root: root)
        precondition(library.selected.id == "default" && library.volume == 1)
        precondition(!SoundEvent.intercomStart.isEnabled(in: defaults))
        precondition(!SoundEvent.intercomEnd.isEnabled(in: defaults))
        precondition(!SoundEvent.receiveEnd.isEnabled(in: defaults))
        defaults.set(true, forKey: SoundEvent.intercomStart.preferenceKey)
        defaults.set(true, forKey: RoomSound.disconnected.preferenceKey)
        precondition(!SoundEvent.lost.isEnabled(in: defaults))
        precondition(!SoundEvent.kicked.isEnabled(in: defaults))
        precondition(!SoundEvent.privateMessage.isEnabled(in: defaults))

        checkGroups(root: root)
        let app = Bundle(path: "build/Xcode/Build/Products/Debug/OpenTS.app")!
        let archive = root.appending(path: "test.otspack")
        for pack in SoundPack.builtIns {
            let data = try pack.export(bundle: app)
            try data.write(to: archive)
            let imported = try SoundPack.importFile(archive, into: root)
            precondition(imported.name == pack.name)
            precondition(imported.clips.count == SoundEvent.allCases.count)
            for event in SoundEvent.allCases {
                let file = try AVAudioFile(forReading: imported.url(for: event, bundle: app)!)
                precondition(file.length > 0 && file.processingFormat.sampleRate == 24_000)
            }
            library.add(imported)
            library.volume = 0.42
            precondition(!library.receivePCM.isEmpty)
            let restored = SoundPackLibrary(defaults: defaults, root: root)
            precondition(restored.selected.id == imported.id && restored.volume == 0.42)
            precondition(SoundEvent.intercomStart.isEnabled(in: defaults))
            precondition(!SoundEvent.receiveEnd.isEnabled(in: defaults))
            try library.removeSelected()
            precondition(library.selected.id == "default")
            precondition(!fm.fileExists(atPath: imported.directory!.path))
        }

        let ts3 = root.appending(path: "legacy", directoryHint: .isDirectory)
        try fm.createDirectory(at: ts3, withIntermediateDirectories: false)
        try "[info]\nname=Legacy\n[soundfiles]\nCONNECTION_CONNECTED=play(\"hello.wav\")"
            .write(to: ts3.appending(path: "settings.ini"), atomically: true, encoding: .utf8)
        try fm.copyItem(at: SoundPack.standard.url(for: .connected, bundle: app)!, to: ts3.appending(path: "hello.wav"))
        let legacy = try SoundPack.importFile(ts3, into: root)
        precondition(legacy.name == "Legacy" && Set(legacy.clips.keys) == ["server.connected", "server.reconnected"])
        precondition(legacy.url(for: .roomChanged, bundle: app) == SoundPack.standard.url(for: .roomChanged, bundle: app))
        let converted = try legacy.export()
        try converted.write(to: archive)
        let second = try SoundPack.importFile(archive, into: root)
        precondition(second.clips == legacy.clips && second.name == legacy.name)
        print("PASS: sound pack preferences, bundled resources, WAVs, import, export, fallback and deletion")
    }

    @MainActor private static func checkGroups(root: URL) {
        let suite = "OpenTS.SoundGroups.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = SoundPackLibrary(defaults: defaults, root: root)
        let groups = SoundEventGroup.allCases
        precondition(groups.count == 5 && groups.flatMap(\.events) == SoundEvent.allCases)
        var toneStates: [Bool] = []
        let token = NotificationCenter.default.publisher(for: RoomSounds.receiveToneChanged)
            .sink { _ in toneStates.append(SoundEvent.receiveEnd.isEnabled(in: defaults)) }
        defer { token.cancel() }
        for group in groups {
            precondition(library.isEnabled(group))
            for event in group.events {
                defaults.set(event != group.events.first, forKey: event.preferenceKey)
            }
            let previous = SoundEvent.allCases.map { $0.isEnabled(in: defaults) }
            library.setEnabled(false, for: group)
            library.setEnabled(false, for: group)
            let restored = SoundPackLibrary(defaults: defaults, root: root)
            precondition(!restored.isEnabled(group))
            for (event, enabled) in zip(SoundEvent.allCases, previous) {
                precondition(event.isEnabled(in: defaults) == (event.group != group && enabled))
                if event.group == group {
                    precondition(!restored.play(event, outputDeviceUID: nil))
                    precondition(!restored.play(event, outputDeviceUID: nil, previewing: true))
                }
            }
            restored.setEnabled(true, for: group)
            precondition(SoundEvent.allCases.map { $0.isEnabled(in: defaults) } == previous)
        }
        precondition(toneStates == [false, true])
        print("PASS: group isolation, persisted switches, preview blocking, intercom tail notifications and restoration")
    }
}
