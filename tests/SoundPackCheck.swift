import AVFoundation
import Combine

@main
enum SoundPackCheck {
    static func checkIncomingChatCues() {
        func line(_ id: UInt64, _ scope: ChatScope, outgoing: Bool = false) -> ChatLine {
            ChatLine(id: id, serverKey: "fixture", outgoing: outgoing, scope: scope, sender: "Peer", text: "Hello")
        }
        let ignored = [
            line(5, .direct(clientId: 2, uid: "blocked")),
            line(6, .room(id: 9), outgoing: true),
            line(7, .server, outgoing: true),
        ]
        let incoming = [
            line(1, .room(id: 1)),
            line(2, .room(id: 2)),
            line(3, .server),
            line(4, .direct(clientId: 1, uid: "peer")),
        ]
        let blocked = { (uid: String) in uid == "blocked" }
        precondition(ClientNotificationKind.incomingChatTargets(in: ignored, isBlocked: blocked).isEmpty)
        // Sound and notification dispatch share a single target per kind, even across conversations.
        let targets = ClientNotificationKind.incomingChatTargets(in: incoming + ignored, isBlocked: blocked)
        precondition(targets == [.roomMessage: .room(id: 2), .serverMessage: .server,
                                 .privateMessage: .direct(uid: "peer")])
    }

    static func checkGain() {
        var quiet: [Int16] = [0, -1_000, 10_000]
        let double = quiet.withUnsafeMutableBufferPointer { SoundClip.amplify($0) }
        precondition(double == 2 && quiet == [0, -2_000, 20_000])
        precondition(SoundClip.attenuation(1.5, gain: double) == 0.75)

        var loud: [Int16] = [-25_000, 10_000, 20_000]
        let limited = loud.withUnsafeMutableBufferPointer { SoundClip.amplify($0) }
        precondition(limited == 32_767.0 / 25_000 && loud == [-32_767, 13_107, 26_214])
        precondition(SoundClip.attenuation(2, gain: limited) == 1)

        for input: [Int16] in [[.min, .max], [0, 0]] {
            var values = input
            let gain = values.withUnsafeMutableBufferPointer { SoundClip.amplify($0) }
            precondition(gain == 1 && values == input)
        }
    }

    static func checkClip(_ url: URL) throws {
        let source = SoundClip(url: url, boost: false)!
        let loud = SoundClip(url: url, boost: true)!
        precondition(source.gain == 1 && source.rate == loud.rate)
        let input = source.pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let output = loud.pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let peak = input.reduce(0) { max($0, abs(Int($1))) }
        precondition(peak > 0 && output.count == input.count)
        let gain = max(1, min(2, 32_767 / Double(peak)))
        precondition(loud.gain == gain)
        for i in input.indices {
            precondition(abs(Double(output[i]) - Double(input[i]) * gain) <= 0.5)
        }
        let player = try AVAudioPlayer(data: loud.wave(), fileTypeHint: AVFileType.wav.rawValue)
        precondition(player.format.sampleRate == Double(source.rate))
        precondition(abs(player.duration * Double(source.rate) - Double(input.count)) < 1)
    }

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
        precondition(SoundEvent.poke.isEnabled(in: defaults))
        defaults.set(false, forKey: ClientNotificationKind.enabledKey)
        for event in [SoundEvent.privateMessage, .roomMessage, .serverMessage] {
            precondition(!event.isEnabled(in: defaults))
            defaults.set(true, forKey: event.preferenceKey)
            precondition(event.isEnabled(in: defaults))
        }
        defaults.set(false, forKey: RoomSound.poke.preferenceKey)
        precondition(!SoundEvent.poke.isEnabled(in: defaults))
        precondition(SoundEvent.privateMessage.isEnabled(in: defaults))

        checkGain()
        checkIncomingChatCues()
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
                try checkClip(pack.url(for: event, bundle: app)!)
                try checkClip(imported.url(for: event, bundle: app)!)
                let file = try AVAudioFile(forReading: imported.url(for: event, bundle: app)!)
                precondition(file.length > 0 && file.processingFormat.sampleRate == 24_000)
            }
            library.add(imported)
            library.volume = 0.42
            let original = library.receiveTone()
            precondition(!original.pcm.isEmpty && original.volume == 0.42)
            let restored = SoundPackLibrary(defaults: defaults, root: root)
            precondition(restored.selected.id == imported.id && restored.volume == 0.42)
            precondition(SoundEvent.intercomStart.isEnabled(in: defaults))
            precondition(!SoundEvent.receiveEnd.isEnabled(in: defaults))
            library.volume = 1
            precondition(library.receiveTone().pcm == original.pcm && library.receiveTone().volume == 1)
            library.volume = 1.75
            let loud = SoundPackLibrary(defaults: defaults, root: root)
            precondition(loud.volume == 1.75)
            let tail = loud.receiveTone()
            let boost = SoundClip(url: imported.url(for: .receiveEnd, bundle: app)!, boost: true)!
            precondition(tail.pcm == boost.pcm && tail.volume == Float(min(1, 1.75 / boost.gain)))
            library.volume = 2
            precondition(library.receiveTone().pcm == boost.pcm && library.receiveTone().volume == 1)
            library.volume = 0
            precondition(library.receiveTone().pcm == original.pcm && library.receiveTone().volume == 0)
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
