import SwiftUI
import UserNotifications

struct AppSettingsView: View {
    @ObservedObject var model: ServerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage(ClientNotificationKind.enabledKey) private var notificationsEnabled = false
    @AppStorage(AwayPreferences.asksForReasonKey) private var asksForAwayReason = true
    @State private var hasIgnoredHostMessages = HostMessagePreferences.hasIgnoredMessages
    @State private var authorization: UNAuthorizationStatus?
    @State private var requestingAuthorization = false
    @State private var authorizationFailed = false
    @State private var showingAudioSettings = false

    var body: some View {
        #if os(iOS)
        NavigationStack {
            settingsForm
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                .sheet(isPresented: $showingAudioSettings) {
                    MicrophoneTestView(settingsAudio: model.audio.voice != nil ? model.audio : nil, showsAudioSettings: true)
                }
        }
        #else
        settingsForm.frame(width: 520, height: 560)
            .sheet(isPresented: $showingAudioSettings) {
                MicrophoneTestView(settingsAudio: model.connectedSession != nil ? model.audio : nil, showsAudioSettings: true)
            }
        #endif
    }

    private var settingsForm: some View {
        Form {
            Button("Audio Settings", systemImage: "slider.horizontal.3") { showingAudioSettings = true }
            Section("Away Status") {
                Toggle("Ask for a reason when setting Away", isOn: $asksForAwayReason)
                if model.connectedSession != nil, !model.server.isEmpty {
                    let key = AwayPreferences.reasonKey(for: model)
                    ServerAwayReasonSetting(server: model.server, key: key).id(key)
                }
            }
            Section("Host Message") {
                Text("Show previously ignored host messages the next time you connect.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Restore Host Message Prompts") {
                    UserDefaults.standard.removeObject(forKey: HostMessagePreferences.key)
                    hasIgnoredHostMessages = false
                }
                .disabled(!hasIgnoredHostMessages)
            }
            Section("System notifications") {
                Toggle("Show system notifications", isOn: Binding(
                    get: { notificationsEnabled }, set: changeNotifications
                ))
                .disabled(requestingAuthorization)
                if notificationsEnabled {
                    ForEach(ClientNotificationKind.allCases, id: \.self) { kind in
                        ClientNotificationToggle(kind: kind)
                    }
                }
                if authorization == .denied {
                    Text("Allow OpenTS notifications in System Settings.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if authorizationFailed {
                    Text("Could not enable system notifications.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Event Sounds") {
                ForEach(ChannelSound.allCases, id: \.self) { cue in
                    ChannelSoundToggle(cue: cue)
                }
            }
            #if os(macOS)
            GlobalShortcutSettings(audio: model.audio)
            #endif
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            hasIgnoredHostMessages = HostMessagePreferences.hasIgnoredMessages
        }
        .task { await refreshAuthorization() }
        .onChange(of: phase) { _, value in
            if value == .active { Task { await refreshAuthorization() } }
        }
    }

    private func changeNotifications(_ enabled: Bool) {
        authorizationFailed = false
        guard enabled else {
            notificationsEnabled = false
            return
        }
        guard !requestingAuthorization else { return }
        requestingAuthorization = true
        Task {
            defer { requestingAuthorization = false }
            do {
                notificationsEnabled = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            } catch {
                authorizationFailed = true
            }
            await refreshAuthorization()
        }
    }

    private func refreshAuthorization() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorization = settings.authorizationStatus
        if settings.authorizationStatus == .denied { notificationsEnabled = false }
    }
}

enum AwayPreferences {
    static let asksForReasonKey = "asksForAwayReason.v1"

    @MainActor static func reasonKey(for model: ServerModel) -> String {
        "awayReason.v1." + (model.channelTreeServerKey ?? "address:" + model.address)
    }
}

private struct ServerAwayReasonSetting: View {
    let server: String
    @AppStorage private var reason: String

    init(server: String, key: String) {
        self.server = server
        _reason = AppStorage(wrappedValue: "", key)
    }

    var body: some View {
        LabeledContent("Server", value: server)
        TextField("Default away reason for this server", text: $reason)
    }
}

#if os(macOS)
private struct GlobalShortcutSettings: View {
    @ObservedObject var audio: VoiceAudio

    var body: some View {
        Section("Global Voice Shortcuts") {
            Toggle("Enable global push to talk", isOn: $audio.globalShortcut)
            TalkShortcutControl()
            Toggle("Enable global whisper", isOn: $audio.globalWhisperShortcut)
            TalkShortcutControl(kind: .whisper)
        }
    }
}
#endif

private struct ClientNotificationToggle: View {
    let kind: ClientNotificationKind
    @AppStorage private var enabled: Bool

    init(kind: ClientNotificationKind) {
        self.kind = kind
        _enabled = AppStorage(wrappedValue: kind.enabledByDefault, kind.preferenceKey)
    }

    var body: some View {
        Toggle(kind.title, isOn: $enabled)
    }
}

private struct ChannelSoundToggle: View {
    let cue: ChannelSound
    @AppStorage private var enabled: Bool

    init(cue: ChannelSound) {
        self.cue = cue
        _enabled = AppStorage(wrappedValue: true, cue.preferenceKey)
    }

    var body: some View {
        Toggle(title, isOn: $enabled)
    }

    private var title: LocalizedStringKey {
        switch cue {
        case .connected: "Server connection sound"
        case .disconnected: "Server disconnection sound"
        case .channelChanged: "Channel switch sound"
        case .memberJoined: "Member joins current channel"
        case .memberLeft: "Member leaves current channel"
        }
    }
}
