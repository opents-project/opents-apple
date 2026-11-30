import Combine
import Foundation

@MainActor
final class WhisperReception: ObservableObject {
    static let shared = WhisperReception()
    private static let storageKey = "blockIncomingWhispers"
    private let defaults: UserDefaults

    @Published var isBlocked: Bool {
        didSet { defaults.set(isBlocked, forKey: Self.storageKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isBlocked = defaults.bool(forKey: Self.storageKey)
    }
}
