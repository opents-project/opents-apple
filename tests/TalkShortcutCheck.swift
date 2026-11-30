#if os(macOS)
import AppKit
import Carbon

@main
enum TalkShortcutCheck {
    static func main() {
        let suite = "opents-talk-shortcut-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Test preferences unavailable") }
        defer { defaults.removePersistentDomain(forName: suite) }

        precondition(TalkShortcut.load(from: defaults) == .standard)
        precondition(TalkShortcut.standard.keyCode == UInt32(kVK_Space))
        precondition(TalkShortcut.standard.modifiers == UInt32(optionKey | shiftKey))
        precondition(TalkShortcut.load(from: defaults, kind: .whisper) == .whisperStandard)
        precondition(!TalkShortcut.whisperStandard.matches(.standard))
        precondition(TalkShortcut(keyDown: event(kVK_ANSI_A, [.shift], character: "A")) == nil)
        precondition(TalkShortcut(keyDown: event(kVK_Escape, [.control], character: "\u{1b}")) == nil)
        precondition(TalkShortcut(keyDown: event(kVK_ANSI_P, [.control], character: "p", repeating: true)) == nil)

        let custom = TalkShortcut(keyDown: event(kVK_ANSI_P, [.control, .option, .capsLock], character: "p"))!
        precondition(custom.keyCode == UInt32(kVK_ANSI_P))
        precondition(custom.modifiers == UInt32(controlKey | optionKey))
        precondition(custom.label == "⌃⌥P")
        let defaultKey = TalkShortcut(keyDown: event(kVK_Space, [.option, .shift], character: " "))!
        precondition(defaultKey.matches(.standard))

        custom.save(to: defaults)
        let reloaded = UserDefaults(suiteName: suite)!
        precondition(TalkShortcut.load(from: reloaded) == custom)
        TalkShortcut.standard.save(to: defaults)
        precondition(defaults.object(forKey: TalkShortcut.storageKey) == nil)
        precondition(TalkShortcut.load(from: reloaded) == .standard)

        custom.save(to: defaults, kind: .whisper)
        precondition(TalkShortcut.load(from: reloaded, kind: .whisper) == custom)
        precondition(TalkShortcut.load(from: reloaded) == .standard)
        TalkShortcut.whisperStandard.save(to: defaults, kind: .whisper)
        precondition(TalkShortcut.load(from: reloaded, kind: .whisper) == .whisperStandard)
        precondition(defaults.object(forKey: TalkShortcutKind.whisper.storageKey) == nil)

        defaults.set(Data([0xff]), forKey: TalkShortcut.storageKey)
        precondition(TalkShortcut.load(from: defaults) == .standard)
        defaults.set(Data(#"{"keyCode":999,"modifiers":256,"keyName":"Invalid"}"#.utf8), forKey: TalkShortcut.storageKey)
        precondition(TalkShortcut.load(from: defaults) == .standard)
        print("Talk shortcut defaults, validation, display and persistence passed")
    }

    private static func event(_ keyCode: Int, _ modifiers: NSEvent.ModifierFlags,
                              character: String, repeating: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: 0, windowNumber: 0, context: nil, characters: character,
                         charactersIgnoringModifiers: character, isARepeat: repeating,
                         keyCode: UInt16(keyCode))!
    }
}
#endif
