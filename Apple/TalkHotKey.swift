#if os(macOS)
import Carbon
import Combine
import CoreGraphics
import Foundation

/// Keep the Carbon registration stable while the active audio connection changes.
@MainActor
final class TalkHotKey: ObservableObject {
    static let shared = TalkHotKey(kind: .talk)
    static let whisper = TalkHotKey(kind: .whisper)

    @Published private(set) var shortcut: TalkShortcut
    private let kind: TalkShortcutKind
    private let signature: OSType
    private let defaults: UserDefaults
    private var registrationID: UInt32 = 0
    private var nextRegistrationID: UInt32 = 0
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private weak var recipient: VoiceAudio?
    private var pendingStop: Task<Void, Never>?
    private var held = false
    private var recording = false
    private var heldKeyReleaseCheck: Timer?

    private init(kind: TalkShortcutKind, defaults: UserDefaults = .standard) {
        self.kind = kind
        signature = kind == .talk ? 0x4F545350 : 0x4F545357 // OTSP / OTSW
        self.defaults = defaults
        shortcut = TalkShortcut.load(from: defaults, kind: kind)
    }

    func activate(for audio: VoiceAudio) -> Bool {
        pendingStop?.cancel()
        pendingStop = nil
        if recipient !== audio { sendHeld(false) }
        recipient = audio
        return start()
    }

    func deactivate(for audio: VoiceAudio) {
        guard recipient === audio else { return }
        sendHeld(false)
        recipient = nil
        // Audio teardown and setup during a switch run in the same main-actor turn.
        // Leave the registration in place so the new route can receive the release.
        pendingStop = Task { [weak self] in
            guard !Task.isCancelled, let self, self.recipient == nil else { return }
            self.pendingStop = nil
            self.stop()
        }
    }

    static func setRecording(_ recording: Bool) {
        for binding in [shared, whisper] {
            binding.recording = recording
            if recording { binding.sendHeld(false) }
        }
    }

    func replaceShortcut(with candidate: TalkShortcut) -> Bool {
        let other = kind == .talk ? Self.whisper : Self.shared
        guard !other.shortcut.matches(candidate) else { return false }
        if !shortcut.matches(candidate) {
            let keepRegistration = recipient != nil || key != nil
            guard !keepRegistration || installHandler() else { return false }
            guard let registration = register(candidate) else {
                if key == nil { stop() }
                return false
            }
            if keepRegistration {
                activateRegistration(registration, keyCode: candidate.keyCode)
                recipient?.shortcutRegistrationRecovered(kind)
            } else {
                UnregisterEventHotKey(registration.key)
            }
        }
        candidate.save(to: defaults, kind: kind)
        shortcut = candidate
        if let activeRecipient = other.recipient, other.key == nil, other.start() {
            activeRecipient.shortcutRegistrationRecovered(other.kind)
        }
        return true
    }

    private func start() -> Bool {
        if key != nil { return true }
        // An existing push-to-talk binding may predate the introduction of the whisper shortcut.
        guard kind != .whisper || !Self.shared.shortcut.matches(shortcut) else { return false }
        guard installHandler(), let registration = register(shortcut) else {
            stop()
            return false
        }
        activateRegistration(registration, keyCode: shortcut.keyCode)
        return true
    }

    private func installHandler() -> Bool {
        if handler != nil { return true }
        let kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let read = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                         EventParamType(typeEventHotKeyID), nil,
                                         MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard read == noErr else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let owner = Unmanaged<TalkHotKey>.fromOpaque(context).takeUnretainedValue()
                guard owner.key != nil, identifier.signature == owner.signature,
                      identifier.id == owner.registrationID else { return OSStatus(eventNotHandledErr) }
                owner.handle(released: GetEventKind(event) == UInt32(kEventHotKeyReleased))
                return noErr
            }
        }, kinds.count, kinds, Unmanaged.passUnretained(self).toOpaque(), &handler)
        return status == noErr
    }

    private func register(_ binding: TalkShortcut) -> (id: UInt32, key: EventHotKeyRef)? {
        nextRegistrationID &+= 1
        let id = EventHotKeyID(signature: signature, id: nextRegistrationID)
        var candidate: EventHotKeyRef?
        guard RegisterEventHotKey(binding.keyCode, binding.modifiers, id, GetApplicationEventTarget(),
                                  OptionBits(kEventHotKeyExclusive), &candidate) == noErr,
              let candidate else { return nil }
        return (id.id, candidate)
    }

    private func activateRegistration(_ registration: (id: UInt32, key: EventHotKeyRef), keyCode: UInt32) {
        clearHeldKey()
        if let key { UnregisterEventHotKey(key) }
        key = registration.key
        registrationID = registration.id
        waitForHeldKeyRelease(CGKeyCode(keyCode))
    }

    private func stop() {
        clearHeldKey()
        if let key { UnregisterEventHotKey(key) }
        key = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    deinit {
        heldKeyReleaseCheck?.invalidate()
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }

    private func handle(released: Bool) {
        if released {
            clearHeldKey()
        } else if !held {
            held = true
            if !recording { sendHeld(true) }
        }
    }

    private func sendHeld(_ held: Bool) {
        switch kind {
        case .talk: recipient?.setShortcutHeld(held)
        case .whisper: recipient?.setWhisperShortcutHeld(held)
        }
    }

    private func clearHeldKey() {
        heldKeyReleaseCheck?.invalidate()
        heldKeyReleaseCheck = nil
        held = false
        sendHeld(false)
    }

    private func waitForHeldKeyRelease(_ keyCode: CGKeyCode) {
        guard CGEventSource.keyState(.combinedSessionState, key: keyCode) else { return }
        held = true
        let check = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard !CGEventSource.keyState(.combinedSessionState, key: keyCode) else { return }
                timer.invalidate()
                self?.heldKeyReleaseCheck = nil
                self?.held = false
            }
        }
        heldKeyReleaseCheck = check
        RunLoop.main.add(check, forMode: .common)
    }
}
#endif
