import Foundation

enum SoundEventGroup: String, CaseIterable, Identifiable {
    case connections, devices, messages, intercom, server

    var id: String { rawValue }
    var preferenceKey: String { "soundGroup.v1." + rawValue }
    var events: [SoundEvent] { SoundEvent.allCases.filter { $0.group == self } }

    func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: preferenceKey) as? Bool ?? true
    }
}

/// The raw values are shared by .otspack manifests and both native clients.
enum SoundEvent: String, CaseIterable, Identifiable, Sendable {
    case connected = "server.connected"
    case disconnected = "server.disconnected"
    case lost = "server.lost"
    case reconnected = "server.reconnected"
    case roomChanged = "room.changed"
    case memberJoined = "room.joined"
    case memberLeft = "room.left"
    case micMuted = "mic.muted"
    case micUnmuted = "mic.unmuted"
    case speakerMuted = "speaker.muted"
    case speakerUnmuted = "speaker.unmuted"
    case privateMessage = "message.private"
    case roomMessage = "message.room"
    case serverMessage = "message.server"
    case poke
    case intercomStart = "intercom.start"
    case intercomEnd = "intercom.end"
    case receiveEnd = "intercom.receiveEnd"
    case intercomFailed = "intercom.failed"
    case moved = "self.moved"
    case kicked = "self.kicked"
    case permissionDenied = "permission.denied"

    var id: String { rawValue }

    var group: SoundEventGroup {
        switch self {
        case .connected, .disconnected, .lost, .reconnected, .roomChanged, .memberJoined, .memberLeft: .connections
        case .micMuted, .micUnmuted, .speakerMuted, .speakerUnmuted: .devices
        case .privateMessage, .roomMessage, .serverMessage, .poke: .messages
        case .intercomStart, .intercomEnd, .receiveEnd, .intercomFailed: .intercom
        case .moved, .kicked, .permissionDenied: .server
        }
    }

    var preferenceKey: String {
        switch self {
        case .connected: RoomSound.connected.preferenceKey
        case .disconnected: RoomSound.disconnected.preferenceKey
        case .roomChanged: RoomSound.roomChanged.preferenceKey
        case .memberJoined: RoomSound.memberJoined.preferenceKey
        case .memberLeft: RoomSound.memberLeft.preferenceKey
        case .poke: RoomSound.poke.preferenceKey
        default: "soundEvent.v1." + rawValue
        }
    }

    func enabledByDefault(in defaults: UserDefaults = .standard) -> Bool {
        switch self {
        case .connected, .disconnected, .roomChanged, .memberJoined, .memberLeft, .poke:
            true
        case .lost, .kicked:
            RoomSound.disconnected.isEnabled(in: defaults)
        case .reconnected:
            RoomSound.connected.isEnabled(in: defaults)
        case .moved:
            RoomSound.roomChanged.isEnabled(in: defaults)
        case .intercomStart, .intercomEnd, .receiveEnd:
            defaults.object(forKey: IntercomCue.soundPreference) as? Bool ?? true
        default:
            false
        }
    }

    func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        group.isEnabled(in: defaults) && (defaults.object(forKey: preferenceKey) as? Bool ?? enabledByDefault(in: defaults))
    }

    var defaultResource: String {
        switch self {
        case .connected: "connected"
        case .disconnected: "disconnected"
        case .roomChanged: "channelChanged"
        case .memberJoined: "memberJoined"
        case .memberLeft: "memberLeft"
        case .poke: "poke"
        case .intercomStart: "intercom_start"
        case .intercomEnd: "intercom_end"
        default: "minimal_" + rawValue
        }
    }
}

struct SoundPack: Identifiable, Sendable {
    let id: String
    let name: String
    let directory: URL?
    let clips: [String: String]

    static let standard = SoundPack(id: "default", name: String(localized: "OpenTS Default"))
    static let builtIns = [
        standard,
        SoundPack(id: "classic", name: String(localized: "TS3 Classic")),
        SoundPack(id: "radio", name: String(localized: "Radio")),
        SoundPack(id: "minimal", name: String(localized: "Minimal")),
        SoundPack(id: "zh", name: String(localized: "Chinese Voice"))
    ]

    private init(id: String, name: String) {
        self.id = id
        self.name = name
        directory = nil
        clips = [:]
    }

    init(directory: URL) throws {
        let file = directory.appending(path: "manifest.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
        guard manifest.formatVersion == 1, !manifest.name.isEmpty, !manifest.sounds.isEmpty,
              manifest.sounds.allSatisfy({ SoundEvent(rawValue: $0.key) != nil && $0.value == $0.key + ".wav" })
        else { throw CocoaError(.fileReadCorruptFile) }
        self.directory = directory
        id = directory.lastPathComponent
        name = manifest.name
        clips = manifest.sounds
    }

    func url(for event: SoundEvent, bundle: Bundle = .main) -> URL? {
        if let directory, let filename = clips[event.id] {
            let file = directory.appending(path: filename)
            if FileManager.default.fileExists(atPath: file.path) { return file }
        } else if directory == nil, id != Self.standard.id,
                  let file = bundle.url(forResource: id + "_" + event.id, withExtension: "wav") {
            return file
        }
        return bundle.url(forResource: event.defaultResource, withExtension: "wav")
    }

    private struct Manifest: Codable {
        var formatVersion = 1
        let name: String
        let sounds: [String: String]
    }

    func export(bundle: Bundle = .main) throws -> Data {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let source = directory ?? scratch.appending(path: "sounds", directoryHint: .isDirectory)
        if directory == nil {
            try fm.createDirectory(at: source, withIntermediateDirectories: false)
            var sounds: [String: String] = [:]
            for event in SoundEvent.allCases {
                guard let file = url(for: event, bundle: bundle) else { throw CocoaError(.fileReadNoSuchFile) }
                let filename = event.id + ".wav"
                try fm.copyItem(at: file, to: source.appending(path: filename))
                sounds[event.id] = filename
            }
            try JSONEncoder().encode(Manifest(name: name, sounds: sounds))
                .write(to: source.appending(path: "manifest.json"))
        }
        let archive = scratch.appending(path: "pack.otspack")
        guard soundPackExport(sourcePath: source.path, destinationPath: archive.path).isEmpty else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try Data(contentsOf: archive)
    }

    static func importFile(_ source: URL, into root: URL) throws -> SoundPack {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        _ = soundPackImport(sourcePath: source.path, destinationPath: directory.path)
        do {
            return try SoundPack(directory: directory)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}
