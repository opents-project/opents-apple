import SwiftUI
import UserNotifications

struct ChannelSoundSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage(ClientNotificationKind.enabledKey) private var notificationsEnabled = false
    @State private var authorization: UNAuthorizationStatus?
    @State private var requestingAuthorization = false
    @State private var authorizationFailed = false

    var body: some View {
        NavigationStack {
            Form {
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
            }
            .formStyle(.grouped)
            .navigationTitle("Notifications and Sounds")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await refreshAuthorization() }
            .onChange(of: phase) { _, value in
                if value == .active { Task { await refreshAuthorization() } }
            }
        }
        #if os(macOS)
        .frame(width: 400, height: 460)
        #else
        .presentationDetents([.medium, .large])
        #endif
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
