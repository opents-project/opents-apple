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
        }
        #else
        TabView {
            settingsForm.tabItem { Label("General", systemImage: "gearshape") }
            SoundPackSettingsView(audio: model.audio).tabItem { Label("Sounds", systemImage: "speaker.wave.2") }
        }
        .frame(width: 520, height: 560)
        #endif
    }

    @AppStorage(AwayPreferences.reasonKey) private var defaultAwayReason = ""

    private var settingsForm: some View {
        Form {
            Section("Away Status") {
                Toggle("Ask for a reason when setting Away", isOn: $asksForAwayReason)
                TextField("Default away reason for OpenTS", text: $defaultAwayReason)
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
            #if os(iOS)
            Section {
                NavigationLink {
                    SoundPackSettingsView(audio: model.audio)
                } label: {
                    Label("Sounds", systemImage: "speaker.wave.2")
                }
            }
            #endif
            TalkGroupHistorySettings()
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

    static let reasonKey = "appAwayReason.v1"
}

#if os(macOS)
private struct GlobalShortcutSettings: View {
    @ObservedObject var audio: VoiceAudio

    var body: some View {
        Section("Global Voice Shortcuts") {
            Toggle("Enable global push to talk", isOn: $audio.globalShortcut)
            TalkShortcutControl()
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
