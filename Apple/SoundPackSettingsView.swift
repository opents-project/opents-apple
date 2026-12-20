import SwiftUI
import UniformTypeIdentifiers

private struct SoundPackDocument: FileDocument {
    static let type = UTType(exportedAs: "org.opents.soundpack", conformingTo: .zip)
    static let readableContentTypes = [type]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

#if os(iOS)
struct PhoneSoundSettingsLink: View {
    @ObservedObject private var library = SoundPackLibrary.shared

    var body: some View {
        NavigationLink {
            SoundPackSettingsView()
        } label: {
            LabeledContent {
                Text(verbatim: library.displayName(for: library.selected)).lineLimit(1)
            } label: {
                Label("Sounds", systemImage: "speaker.wave.2")
            }
        }
    }
}
#endif

struct SoundPackSettingsView: View {
    #if os(macOS)
    let audio: VoiceAudio
    #endif
    @ObservedObject private var library = SoundPackLibrary.shared
    @State private var choosingFile = false
    @State private var confirmingDelete = false
    @State private var exporting = false
    @State private var document: SoundPackDocument?
    @State private var busy = false
    @State private var failure: String?
    #if os(macOS)
    @State private var ts3Folders: [URL] = []
    #endif

    var body: some View {
        Form {
            packControls
            #if os(macOS)
            Section {
                LabeledContent("Sound volume") {
                    volumeSlider.frame(width: 180)
                    Text(verbatim: library.volume.formatted(.percent))
                        .monospacedDigit()
                        .frame(minWidth: 44, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            .disabled(busy)
            #endif
            ForEach(SoundEventGroup.allCases) { group in
                sounds(group)
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
        .navigationTitle("Sounds")
        .navigationBarTitleDisplayMode(.inline)
        #else
        .onAppear { ts3Folders = Self.localTS3Packs() }
        #endif
        .onDisappear { library.stopPreview() }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data, .folder]) { result in
            switch result {
            case .success(let url): importPack(url)
            case .failure(let error): failure = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentTypes: [SoundPackDocument.type], defaultFilename: "OpenTS-\(library.selected.id).otspack") { result in
            document = nil
            if case .failure(let error) = result { failure = error.localizedDescription }
        } onCancellation: {
            document = nil
        }
        .alert("Sound Pack", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: failure ?? "") }
    }

    private var volumeSlider: some View {
        Slider(value: Binding(
            get: { library.volume },
            set: {
                let volume = ($0 * 100).rounded() / 100
                if volume != library.volume { library.volume = volume }
            }
        ), in: SoundClip.volumeRange) {
            Text("Sound volume")
        }
        .labelsHidden()
        .frame(maxWidth: .infinity)
        .accessibilityLabel("Sound volume")
        .accessibilityValue(Text(verbatim: library.volume.formatted(.percent)))
    }

    private var packControls: some View {
        Section {
            Picker("Sound Pack", selection: Binding(get: { library.selected.id }, set: library.select)) {
                ForEach(library.packs) { pack in
                    Text(verbatim: library.displayName(for: pack)).tag(pack.id)
                }
            }
            .pickerStyle(.menu)
            if library.selected.directory != nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Imported · \(library.selected.clips.count)/\(SoundEvent.allCases.count) sounds")
                    if library.selected.clips.count < SoundEvent.allCases.count {
                        Text("Missing sounds use OpenTS defaults.")
                    }
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            #if os(iOS)
            VStack(alignment: .leading) {
                LabeledContent("Sound volume", value: library.volume.formatted(.percent))
                volumeSlider
                Capsule()
                    .fill(.secondary)
                    .frame(width: 2, height: 5)
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
            }
            #endif
            HStack {
                Menu {
                    Button("Import sound pack…", systemImage: "square.and.arrow.down") { choosingFile = true }
                    #if os(macOS)
                    if !ts3Folders.isEmpty {
                        Menu("Import from TeamSpeak 3", systemImage: "folder") {
                            ForEach(ts3Folders, id: \.self) { url in
                                Button { importPack(url) } label: { Text(verbatim: Self.folderName(url)) }
                            }
                        }
                    }
                    #endif
                    Button("Export sound pack…", systemImage: "square.and.arrow.up") { exportPack() }
                    if library.selected.directory != nil {
                        Divider()
                        Button("Delete sound pack…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    }
                } label: {
                    Label("Manage Sound Packs", systemImage: "waveform.badge.plus")
                }
                .confirmationDialog("Delete “\(library.selected.name)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        do { try library.removeSelected() }
                        catch { failure = error.localizedDescription }
                    }
                }
                if busy { ProgressView().controlSize(.small) }
            }
        } footer: {
            Text("Import an .otspack, .ts3_soundpack, ZIP archive or an unpacked sound pack folder.")
        }
        .disabled(busy)
    }

    private func sounds(_ group: SoundEventGroup) -> some View {
        let enabled = library.isEnabled(group)
        return Section {
            ForEach(group.events) { event in
                SoundSwitch(event: event, muted: library.volume == 0) {
                    #if os(macOS)
                    let device = audio.devices.actual[.output]?.uid
                    #else
                    let device: String? = nil
                    #endif
                    if !library.play(event, outputDeviceUID: device, previewing: true) {
                        failure = String(localized: "Couldn’t play this sound.")
                    }
                }
                .disabled(!enabled)
                #if os(macOS)
                .opacity(enabled ? 1 : 0.6)
                #endif
            }
        } header: {
            HStack {
                Text(group.title).accessibilityAddTraits(.isHeader)
                Spacer()
                Toggle(group.title, isOn: Binding(
                    get: { library.isEnabled(group) },
                    set: { library.setEnabled($0, for: group) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel(Text(group.title))
                .accessibilityHint("Turning this group off preserves your individual sound settings.")
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func importPack(_ source: URL) {
        busy = true
        let root = SoundPackLibrary.root
        Task {
            defer { busy = false }
            do {
                let pack = try await Task.detached(priority: .userInitiated) {
                    try SoundPack.importFile(source, into: root)
                }.value
                library.add(pack)
            } catch {
                failure = String(localized: "Couldn’t import the sound pack. Select a single pack up to 32 MB with supported WAV clips up to 10 seconds each.")
            }
        }
    }

    private func exportPack() {
        busy = true
        let pack = library.selected
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) { try pack.export() }.value
                document = SoundPackDocument(data: data)
                exporting = true
            } catch {
                failure = String(localized: "Couldn’t export this sound pack.")
            }
        }
    }

    #if os(macOS)
    private static func localTS3Packs() -> [URL] {
        let fm = FileManager.default
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.teamspeak.TeamSpeak3")
            ?? URL(filePath: "/Applications/TeamSpeak 3 Client.app")
        let roots = [app.appending(path: "Contents/SharedSupport/sound"),
                     URL.applicationSupportDirectory.appending(path: "TeamSpeak 3/sound")]
        return roots.flatMap { root -> [URL] in
            let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            return folders.filter {
                !["nosounds", "default_speech"].contains($0.lastPathComponent)
                && fm.fileExists(atPath: $0.appending(path: "settings.ini").path)
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    private static func folderName(_ url: URL) -> String {
        switch url.lastPathComponent {
        case "default": String(localized: "Default (Female)")
        case "default_male": String(localized: "Default (Male)")
        default: url.lastPathComponent
        }
    }
    #endif
}

private struct SoundSwitch: View {
    let event: SoundEvent
    let muted: Bool
    let preview: () -> Void
    @AppStorage private var enabled: Bool

    init(event: SoundEvent, muted: Bool, preview: @escaping () -> Void) {
        self.event = event
        self.muted = muted
        self.preview = preview
        _enabled = AppStorage(wrappedValue: event.enabledByDefault(), event.preferenceKey)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(event.title)
            Spacer()
            Button(action: preview) {
                Image(systemName: "play.circle")
                    .imageScale(.large)
                    #if os(iOS)
                    .frame(width: 44, height: 44)
                    #else
                    .frame(width: 28, height: 24)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(muted)
            .accessibilityLabel(Text("Preview sound") + Text(" ") + Text(event.title))
            .help("Preview sound")
            Toggle(event.title, isOn: $enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .onChange(of: enabled) {
                    if event == .receiveEnd { SoundPackLibrary.shared.notifyToneChanged() }
                }
        }
    }
}

private extension SoundEventGroup {
    var title: LocalizedStringKey {
        switch self {
        case .connections: "Connections & Rooms"
        case .devices: "Microphone & Speakers"
        case .messages: "Messages"
        case .intercom: "Intercom"
        case .server: "Server Events"
        }
    }
}

private extension SoundEvent {
    var title: LocalizedStringKey {
        switch self {
        case .connected: "Server connection sound"
        case .disconnected: "Server disconnection sound"
        case .lost: "Connection lost"
        case .reconnected: "Reconnected to server"
        case .roomChanged: "Room switch sound"
        case .memberJoined: "Member joins current room"
        case .memberLeft: "Member leaves current room"
        case .micMuted: "Microphone muted"
        case .micUnmuted: "Microphone unmuted"
        case .speakerMuted: "Speakers muted"
        case .speakerUnmuted: "Speakers unmuted"
        case .privateMessage: "Private message received"
        case .roomMessage: "Room message received"
        case .serverMessage: "Server message received"
        case .poke: "Pokes"
        case .intercomStart: "Transmission started"
        case .intercomEnd: "Transmission ended"
        case .receiveEnd: "Reception ended"
        case .intercomFailed: "Transmission failed"
        case .moved: "Moved to another room"
        case .kicked: "Kicked from server"
        case .permissionDenied: "Permission denied"
        }
    }
}
