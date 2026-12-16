import Foundation
import UserNotifications
#if os(macOS)
import AppKit
#elseif os(iOS)
import Combine
import UIKit
#endif

enum ClientNotificationKind: String, CaseIterable {
    case privateMessage, roomMessage, serverMessage, poke, intercom, connectionInterrupted

    static let enabledKey = "clientNotifications.v1.enabled"

    var preferenceKey: String { "clientNotifications.v1." + rawValue }

    var enabledByDefault: Bool {
        self != .intercom && self != .roomMessage && self != .serverMessage
    }

    var title: String {
        switch self {
        case .privateMessage: String(localized: "New private message")
        case .roomMessage: String(localized: "New room message")
        case .serverMessage: String(localized: "New server message")
        case .intercom: String(localized: "Incoming intercom")
        case .poke: String(localized: "You were poked")
        case .connectionInterrupted: String(localized: "Server connection interrupted")
        }
    }

    init(chat: ChatScope) {
        switch chat {
        case .direct: self = .privateMessage
        case .room: self = .roomMessage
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
    nonisolated static let intercomKey = "opents.intercom"
    nonisolated static let pokeKey = "opents.poke"

    private static var postedPokes: Set<UUID> = []

    static func withdrawPokes(_ ids: [UUID]) {
        let identifiers = ids.filter { postedPokes.remove($0) != nil }.map(\.uuidString)
        guard !identifiers.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    static func post(_ kind: ClientNotificationKind, connectionID: UUID, chat: ChatConversation? = nil,
                     pokeID: UUID? = nil) {
        // The app already shows incoming events when it is active.
        guard kind.isEnabled(in: .standard), !applicationIsActive else { return }

        let content = UNMutableNotificationContent()
        if let pokeID {
            postedPokes.insert(pokeID)
            content.userInfo[pokeKey] = pokeID.uuidString
        }
        content.title = kind.title
        content.body = String(localized: "Open OpenTS to view the event.")
        content.threadIdentifier = connectionID.uuidString + "." + kind.rawValue
        #if os(iOS)
        if let chat, let target = try? JSONEncoder().encode(MobileChatNotification(connectionID: connectionID, chat: chat)) {
            content.userInfo[MobileChatNotification.payloadKey] = target
        }
        #endif
        // A long transmission can span several archive chunks. Keep one alert per connection.
        if kind == .intercom { content.userInfo[intercomKey] = connectionID.uuidString }
        let identifier = kind == .intercom ? content.threadIdentifier : (pokeID ?? UUID()).uuidString
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    static var applicationIsActive: Bool {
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

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                           withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        // The async delegate bridge can finish off-main while UIKit restores the scene.
        Task { @MainActor in
            defer { completionHandler() }
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
            let info = response.notification.request.content.userInfo
            if let value = info[ClientNotifications.intercomKey] as? String, let id = UUID(uuidString: value) {
                tabs?.openNotifiedIntercom(id)
                return
            }
            if let value = info[ClientNotifications.pokeKey] as? String, let id = UUID(uuidString: value) {
                tabs?.pokeInbox.present(id, highlight: true)
                return
            }
            guard let payload = info[MobileChatNotification.payloadKey] as? Data,
                  let target = try? JSONDecoder().decode(MobileChatNotification.self, from: payload) else { return }
            openedChat = target
        }
    }
}
#endif
