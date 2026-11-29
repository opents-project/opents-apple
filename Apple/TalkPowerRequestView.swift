import SwiftUI

struct TalkPowerTarget: Identifiable {
    let session: Session
    let generation: UInt64
    let channel: UInt64
    let id = UUID()
}

extension RoomMember {
    func hasTalkPower(required: Int32?) -> Bool {
        talkPowerGranted || (required.map { talkPower >= $0 } ?? true)
    }
}

extension Room {
    var localMemberHasTalkPower: Bool {
        memberDetails.first(where: \.isSelf)?.hasTalkPower(required: neededTalkPower) ?? true
    }
}

struct TalkPowerRequestView: View {
    let send: (String) async -> TalkPowerFailure?
    @Environment(\.dismiss) private var dismiss
    @State private var reason = ""
    @State private var sending = false
    @State private var failure: TalkPowerFailure?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Reason (optional)", text: $reason)
                if let failure {
                    Text(verbatim: failure.userMessage).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .disabled(sending)
            .navigationTitle("Request Talk Power")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        Task { await request() }
                    }
                    .disabled(sending)
                }
            }
        }
        .interactiveDismissDisabled(sending)
        #if os(macOS)
        .frame(minWidth: 390, minHeight: 190)
        #endif
    }

    private func request() async {
        guard !sending else { return }
        sending = true
        failure = await send(reason.trimmingCharacters(in: .whitespacesAndNewlines))
        sending = false
        if failure == nil { dismiss() }
    }
}

extension TalkPowerFailure {
    var userMessage: String {
        switch self {
        case .permissionDenied(let permission):
            if let permission {
                return String(localized: "The server denied this talk power change (permission ID: \(String(permission))).")
            }
            return String(localized: "The server denied this talk power change.")
        case .serverRejected(let code, let reason):
            return String(localized: "The server declined the talk power change: \(reason) (error code: \(String(code))).")
        case .notConfirmed:
            return String(localized: "The server did not confirm the talk power change.")
        case .interrupted:
            return String(localized: "Connection interrupted")
        case .busy:
            return String(localized: "A talk power change is already in progress.")
        case .channelChanged:
            return String(localized: "Your current channel has changed.")
        case .memberUnavailable:
            return String(localized: "Member is no longer available")
        case .other(let message):
            return NSLocalizedString(message, comment: "Talk power error")
        }
    }
}
