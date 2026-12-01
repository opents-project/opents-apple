import SwiftUI

enum VoiceCaptureMode: String, Codable, CaseIterable {
    case pushToTalk
    case voiceActivation
    case continuous

    static func saved(for serverKey: String) -> Self {
        UserDefaults.standard.string(forKey: preferenceKey(for: serverKey))
            .flatMap(Self.init(rawValue:)) ?? .pushToTalk
    }

    func save(for serverKey: String) {
        UserDefaults.standard.set(rawValue, forKey: Self.preferenceKey(for: serverKey))
    }

    private static func preferenceKey(for serverKey: String) -> String {
        "connectionCaptureMode.v1." + serverKey
    }

    var label: LocalizedStringKey {
        switch self {
        case .pushToTalk: "Push to talk"
        case .voiceActivation: "Voice activation"
        case .continuous: "Continuous transmission"
        }
    }
}

private struct CaptureProfile: Codable, Identifiable {
    var id = UUID()
    var name: String
    var mode: VoiceCaptureMode
    var threshold: Double
    var inputUID: String?
}

struct CaptureProfilesView: View {
    @ObservedObject var audio: VoiceAudio
    @Environment(\.dismiss) private var dismiss
    @AppStorage("voiceCaptureProfiles.v1") private var savedProfiles = Data()
    @State private var name = ""

    private var profiles: [CaptureProfile] {
        (try? JSONDecoder().decode([CaptureProfile].self, from: savedProfiles)) ?? []
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Saved profiles") {
                    if profiles.isEmpty { Text("No capture profiles").foregroundStyle(.secondary) }
                    ForEach(profiles) { profile in
                        HStack {
                            Button {
                                audio.setCaptureMode(profile.mode)
                                audio.threshold = min(-10, max(-70, profile.threshold))
                                #if os(macOS)
                                audio.selectDevice(.input, uid: profile.inputUID)
                                #endif
                                dismiss()
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(verbatim: profile.name)
                                    Text(profile.mode.label).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Button(role: .destructive) {
                                save(profiles.filter { $0.id != profile.id })
                            } label: {
                                Label("Delete profile", systemImage: "trash").labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                Section("Save current settings") {
                    TextField("Profile name", text: $name)
                    Button("Save profile") {
                        var updated = profiles
                        var profile = CaptureProfile(name: trimmedName, mode: audio.captureMode, threshold: audio.threshold)
                        #if os(macOS)
                        profile.inputUID = audio.devices.preferred[.input]
                        #endif
                        if let index = updated.firstIndex(where: { $0.name == trimmedName }) {
                            updated[index] = profile
                        } else {
                            updated.append(profile)
                        }
                        save(updated)
                        name = ""
                    }
                    .disabled(trimmedName.isEmpty)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Capture profiles")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 320)
        #endif
    }

    private func save(_ profiles: [CaptureProfile]) {
        if let encoded = try? JSONEncoder().encode(profiles) { savedProfiles = encoded }
    }
}
