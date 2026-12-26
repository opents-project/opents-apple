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

/// Manual input belongs to one capture route. A late press while that route
/// is unavailable must not be replayed when another session takes over.
struct ManualTalkState {
    enum Source { case button, shortcut, continuous }

    private var button = false
    private var shortcut = false
    private(set) var continuous = false
    var held: Bool { button || shortcut }

    mutating func set(_ source: Source, _ pressed: Bool, enabled: Bool) {
        let value = pressed && enabled
        switch source {
        case .button: button = value
        case .shortcut: shortcut = value
        case .continuous: continuous = value
        }
    }

    mutating func releaseView() {
        button = false
        continuous = false
    }

    mutating func suspend() {
        self = Self()
    }
}
