#if os(macOS)
import AppKit
import Carbon

enum TalkShortcutKind {
    case talk, whisper

    var defaultShortcut: TalkShortcut { self == .talk ? .standard : .whisperStandard }
    var storageKey: String { self == .talk ? TalkShortcut.storageKey : "globalWhisperShortcutBinding.v1" }
}

struct TalkShortcut: Codable, Equatable {
    static let storageKey = "globalTalkShortcutBinding.v1"
    static let standard = TalkShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey), keyName: "Space")
    static let whisperStandard = TalkShortcut(keyCode: UInt32(kVK_ANSI_W), modifiers: UInt32(optionKey | shiftKey), keyName: "W")
    private static let modifierSymbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
    private static let unsupportedKeys = [
        kVK_Escape, kVK_CapsLock, kVK_Function, kVK_Command, kVK_RightCommand,
        kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption, kVK_Control, kVK_RightControl,
        kVK_VolumeUp, kVK_VolumeDown, kVK_Mute,
    ].map(UInt32.init)

    let keyCode: UInt32
    let modifiers: UInt32
    let keyName: String

    private init(keyCode: UInt32, modifiers: UInt32, keyName: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyName = keyName
    }

    init?(keyDown event: NSEvent) {
        guard event.type == .keyDown, !event.isARepeat else { return nil }
        var modifiers: UInt32 = 0
        if event.modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
        if event.modifierFlags.contains(.option) { modifiers |= UInt32(optionKey) }
        if event.modifierFlags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        if event.modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
        guard let keyName = Self.name(of: event) else { return nil }
        self.init(keyCode: UInt32(event.keyCode), modifiers: modifiers, keyName: keyName)
        guard isValid else { return nil }
    }

    var label: String {
        Self.modifierSymbols.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined()
            + (keyCode == UInt32(kVK_Space) ? String(localized: "Space") : keyName)
    }

    func matches(_ other: TalkShortcut) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
    }

    static func load(from defaults: UserDefaults, kind: TalkShortcutKind = .talk) -> Self {
        guard let data = defaults.data(forKey: kind.storageKey),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else { return kind.defaultShortcut }
        return value
    }

    func save(to defaults: UserDefaults, kind: TalkShortcutKind = .talk) {
        if self == kind.defaultShortcut {
            defaults.removeObject(forKey: kind.storageKey)
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: kind.storageKey)
        }
    }

    private var isValid: Bool {
        keyCode < 128 && !Self.unsupportedKeys.contains(keyCode)
            && modifiers & UInt32(controlKey | optionKey | cmdKey) != 0
            && modifiers & ~UInt32(controlKey | optionKey | shiftKey | cmdKey) == 0
            && !keyName.isEmpty && keyName.count <= 12
            && keyName.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    private static func name(of event: NSEvent) -> String? {
        switch Int(event.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return, kVK_ANSI_KeypadEnter: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        default:
            if let special = event.specialKey?.rawValue, (NSF1FunctionKey ... NSF35FunctionKey).contains(special) {
                return "F\(special - NSF1FunctionKey + 1)"
            }
            let key = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers ?? ""
            guard key.count == 1, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return key.uppercased()
        }
    }
}
#endif
