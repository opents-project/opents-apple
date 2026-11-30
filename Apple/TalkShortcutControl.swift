#if os(macOS)
import AppKit
import Carbon
import SwiftUI

struct TalkShortcutControl: View {
    @ObservedObject private var hotKey: TalkHotKey
    private let kind: TalkShortcutKind
    @State private var monitor: Any?
    @State private var recordingWindow: NSWindow?
    @State private var feedback: LocalizedStringKey?

    init(kind: TalkShortcutKind = .talk) {
        self.kind = kind
        _hotKey = ObservedObject(wrappedValue: kind == .talk ? TalkHotKey.shared : TalkHotKey.whisper)
    }

    private var title: LocalizedStringKey { kind == .talk ? "Push-to-talk shortcut" : "Whisper shortcut" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent(title) {
                Text(verbatim: hotKey.shortcut.label)
            }
            if let feedback {
                Text(feedback).font(.caption).foregroundStyle(.red)
            } else if monitor != nil {
                Text("Press a key with Control, Option, or Command. Press Escape to cancel.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                if monitor != nil {
                    Button("Cancel recording", action: stopRecording)
                } else {
                    Button("Record shortcut", action: startRecording)
                }
                Spacer()
                Button("Restore default") { apply(kind.defaultShortcut) }
                    .disabled(monitor != nil || hotKey.shortcut == kind.defaultShortcut)
            }
        }
        .padding()
        .frame(width: 300)
        .onDisappear(perform: stopRecording)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, window === recordingWindow { stopRecording() }
        }
        .onExitCommand(perform: monitor == nil ? nil : stopRecording)
    }

    private func startRecording() {
        guard monitor == nil, let window = NSApp.keyWindow else { return }
        feedback = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            let consumed = MainActor.assumeIsolated {
                guard let window, window.isKeyWindow, event.window == nil || event.window === window else { return false }
                if !event.isARepeat {
                    if event.keyCode == UInt16(kVK_Escape) {
                        stopRecording()
                    } else if let candidate = TalkShortcut(keyDown: event) {
                        stopRecording()
                        apply(candidate)
                    } else {
                        feedback = "Use a key with Control, Option, or Command."
                    }
                }
                return true
            }
            return consumed ? nil : event
        }
        guard monitor != nil else { return }
        recordingWindow = window
        TalkHotKey.setRecording(true)
    }

    private func stopRecording() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        recordingWindow = nil
        feedback = nil
        TalkHotKey.setRecording(false)
    }

    private func apply(_ candidate: TalkShortcut) {
        feedback = hotKey.replaceShortcut(with: candidate) ? nil : "This shortcut is unavailable. The previous shortcut was kept."
    }
}
#endif
