import SwiftUI

enum VoiceCaptureMode: String, CaseIterable {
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

    var systemImage: String {
        switch self {
        case .pushToTalk: "hand.tap"
        case .voiceActivation: "waveform"
        case .continuous: "mic.fill"
        }
    }
}
