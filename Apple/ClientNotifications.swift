import Foundation
import UserNotifications
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum ClientNotificationKind: String, CaseIterable {
    case privateMessage, channelMessage, serverMessage, poke, connectionInterrupted

    static let enabledKey = "clientNotifications.v1.enabled"

    var preferenceKey: String { "clientNotifications.v1." + rawValue }

    var enabledByDefault: Bool {
        self != .channelMessage && self != .serverMessage
    }

    var title: String {
        switch self {
        case .privateMessage: String(localized: "New private message")
        case .channelMessage: String(localized: "New channel message")
        case .serverMessage: String(localized: "New server message")
        case .poke: String(localized: "You were poked")
        case .connectionInterrupted: String(localized: "Server connection interrupted")
        }
    }

    init(chat: ChatScope) {
        switch chat {
        case .direct: self = .privateMessage
        case .channel: self = .channelMessage
        case .server: self = .serverMessage
        }
    }

    func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: Self.enabledKey)
            && (defaults.object(forKey: preferenceKey) as? Bool ?? enabledByDefault)
    }

    static func incomingChatKinds(in lines: [ChatLine], isBlocked: (String) -> Bool) -> Set<Self> {
        var kinds = Set<Self>()
        for line in lines where !line.outgoing {
            if case .direct(_, let uid) = line.scope, isBlocked(uid) { continue }
            kinds.insert(Self(chat: line.scope))
        }
        return kinds
    }
}

@MainActor
enum ClientNotifications {
    static func post(_ kind: ClientNotificationKind, connectionID: UUID) {
        // The app already shows incoming events when it is active.
        guard kind.isEnabled(in: .standard), !applicationIsActive else { return }

        let content = UNMutableNotificationContent()
        content.title = kind.title
        content.body = String(localized: "Open OpenTS to view the event.")
        content.threadIdentifier = connectionID.uuidString + "." + kind.rawValue
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    private static var applicationIsActive: Bool {
        #if os(macOS)
        NSApplication.shared.isActive
        #elseif os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }
}
