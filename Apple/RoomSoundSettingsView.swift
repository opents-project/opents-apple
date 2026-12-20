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

    #if os(macOS)
    private enum Pane: String { case general, audio, sounds, notifications, intercom, shortcuts }
    @AppStorage("mac.settingsPane") private var pane = Pane.general
    #else
    private enum Pane: Hashable { case general, notifications, sounds, intercom }
    @State private var selectedPane: Pane? = .general
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    #endif

    var body: some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            NavigationSplitView(preferredCompactColumn: $compactColumn) {
                List(selection: $selectedPane) {
                    NavigationLink(value: Pane.general) { Label("General", systemImage: "gearshape") }
                    NavigationLink(value: Pane.notifications) { Label("Notifications", systemImage: "bell") }
                    NavigationLink(value: Pane.sounds) { Label("Sounds", systemImage: "speaker.wave.2") }
                    NavigationLink(value: Pane.intercom) {
                        Label("Intercom", systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 320)
                .navigationTitle("Settings")
                .toolbar { doneButton }
            } detail: {
                settingsDetail.navigationBarTitleDisplayMode(.inline)
            }
            .navigationSplitViewStyle(.balanced)
            .mobileManagementPage()
        } else {
            NavigationStack {
                settingsForm
                    .navigationTitle("Settings")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { doneButton }
            }
        }
        #else
        TabView(selection: $pane) {
            settingsForm.tabItem { Label("General", systemImage: "gearshape") }.tag(Pane.general)
            MicrophoneTestView(settingsAudio: model.connectedSession == nil ? nil : model.audio,
                               showsAudioSettings: true, embedded: true)
                .id(model.connectedSession == nil ? nil : ObjectIdentifier(model.audio))
                .tabItem { Label("Audio", systemImage: "mic") }.tag(Pane.audio)
            SoundPackSettingsView(audio: model.audio)
                .tabItem { Label("Sounds", systemImage: "speaker.wave.2") }.tag(Pane.sounds)
            Form { notificationSettings }
                .formStyle(.grouped)
                .tabItem { Label("Notifications", systemImage: "bell") }.tag(Pane.notifications)
            Form { TalkGroupHistorySettings() }
                .formStyle(.grouped)
                .tabItem { Label("Intercom", systemImage: "antenna.radiowaves.left.and.right") }.tag(Pane.intercom)
            Form { GlobalShortcutSettings(audio: model.audio) }
                .formStyle(.grouped)
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }.tag(Pane.shortcuts)
        }
        .frame(width: 580, height: 560)
        #endif
    }

    @AppStorage(AwayPreferences.reasonKey) private var defaultAwayReason = ""

    #if os(iOS)
    private var doneButton: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
        }
    }

    @ViewBuilder private var settingsDetail: some View {
        switch selectedPane {
        case .general, nil:
            settingsForm.navigationTitle("General")
        case .notifications:
            Form { notificationSettings }.navigationTitle("Notifications")
        case .sounds:
            SoundPackSettingsView(audio: model.audio)
        case .intercom:
            Form { TalkGroupHistorySettings() }.navigationTitle("Intercom")
        }
    }
    #endif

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
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom != .pad {
                notificationSettings
                Section {
                    NavigationLink {
                        SoundPackSettingsView(audio: model.audio)
                    } label: {
                        Label("Sounds", systemImage: "speaker.wave.2")
                    }
                }
                TalkGroupHistorySettings()
            }
            #endif
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            hasIgnoredHostMessages = HostMessagePreferences.hasIgnoredMessages
        }
    }

    private var notificationSettings: some View {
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
