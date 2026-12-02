import Foundation
import UserNotifications
#if os(macOS)
import AppKit
#elseif os(iOS)
import Combine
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

    static func incomingChatTargets(in lines: [ChatLine], isBlocked: (String) -> Bool) -> [Self: ChatConversation] {
        var targets: [Self: ChatConversation] = [:]
        for line in lines where !line.outgoing {
            if case .direct(_, let uid) = line.scope, isBlocked(uid) { continue }
            targets[Self(chat: line.scope)] = ChatConversation(line.scope)
        }
        return targets
    }
}

@MainActor
enum ClientNotifications {
    static func post(_ kind: ClientNotificationKind, connectionID: UUID, chat: ChatConversation? = nil) {
        // The app already shows incoming events when it is active.
        guard kind.isEnabled(in: .standard), !applicationIsActive else { return }

        let content = UNMutableNotificationContent()
        content.title = kind.title
        content.body = String(localized: "Open OpenTS to view the event.")
        content.threadIdentifier = connectionID.uuidString + "." + kind.rawValue
        #if os(iOS)
        if let chat, let target = try? JSONEncoder().encode(MobileChatNotification(connectionID: connectionID, chat: chat)) {
            content.userInfo[MobileChatNotification.payloadKey] = target
        }
        #endif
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

#if os(iOS)
struct MobileChatNotification: Codable {
    static let payloadKey = "opents.chat"
    let connectionID: UUID
    let chat: ChatConversation
}

@MainActor
final class MobileNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    @Published private(set) var openedChat: MobileChatNotification?
    weak var tabs: ServerTabs?

    func applicationWillTerminate(_ application: UIApplication) {
        guard let sessions = tabs?.requestTerminationDisconnects() else { return }
        TerminationDisconnects.wait(for: sessions, milliseconds: 250)
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let payload = response.notification.request.content.userInfo[MobileChatNotification.payloadKey] as? Data,
              let target = try? JSONDecoder().decode(MobileChatNotification.self, from: payload) else { return }
        await MainActor.run { openedChat = target }
    }
}
#endif
