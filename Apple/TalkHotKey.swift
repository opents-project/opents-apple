#if os(macOS)
import Carbon
import CoreGraphics
import Foundation

/// Keep the Carbon registration stable while the active audio connection changes.
@MainActor
final class TalkHotKey {
    static let shared = TalkHotKey()

    private static let signature: OSType = 0x4F545350 // OTSP
    private var registrationID: UInt32 = 0
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private weak var recipient: VoiceAudio?
    private var pendingStop: Task<Void, Never>?
    private var held = false
    private var spaceReleaseCheck: Timer?

    private init() {}

    func activate(for audio: VoiceAudio) -> Bool {
        pendingStop?.cancel()
        pendingStop = nil
        recipient = audio
        return start()
    }

    func deactivate(for audio: VoiceAudio) {
        guard recipient === audio else { return }
        recipient = nil
        // Audio teardown and setup during a switch run in the same main-actor turn.
        // Leave the registration in place so the new route can receive the release.
        pendingStop = Task { [weak self] in
            guard !Task.isCancelled, let self, self.recipient == nil else { return }
            self.pendingStop = nil
            self.stop()
        }
    }

    private func start() -> Bool {
        if key != nil { return true }
        let kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let read = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                         EventParamType(typeEventHotKeyID), nil,
                                         MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard read == noErr else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let owner = Unmanaged<TalkHotKey>.fromOpaque(context).takeUnretainedValue()
                guard owner.key != nil, identifier.signature == TalkHotKey.signature,
                      identifier.id == owner.registrationID else { return OSStatus(eventNotHandledErr) }
                owner.handle(released: GetEventKind(event) == UInt32(kEventHotKeyReleased))
                return noErr
            }
        }, kinds.count, kinds, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return false }
        registrationID &+= 1
        let id = EventHotKeyID(signature: Self.signature, id: registrationID)
        if RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey | shiftKey), id, target,
                               OptionBits(kEventHotKeyExclusive), &key) == noErr {
            waitForHeldSpaceRelease()
            return true
        }
        stop()
        return false
    }

    private func stop() {
        spaceReleaseCheck?.invalidate()
        spaceReleaseCheck = nil
        held = false
        if let key { UnregisterEventHotKey(key) }
        key = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    deinit {
        spaceReleaseCheck?.invalidate()
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }

    private func handle(released: Bool) {
        if released {
            spaceReleaseCheck?.invalidate()
            spaceReleaseCheck = nil
            held = false
            recipient?.setShortcutHeld(false)
        } else if !held {
            held = true
            recipient?.setShortcutHeld(true)
        }
    }

    private func waitForHeldSpaceRelease() {
        guard Self.spaceIsDown else { return }
        held = true
        let check = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard !Self.spaceIsDown else { return }
                timer.invalidate()
                self?.spaceReleaseCheck = nil
                self?.held = false
            }
        }
        spaceReleaseCheck = check
        RunLoop.main.add(check, forMode: .common)
    }

    private static var spaceIsDown: Bool {
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Space))
    }
}
#endif
