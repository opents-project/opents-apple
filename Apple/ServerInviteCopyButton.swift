import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ServerInviteCopyButton: View {
    let address: String
    var roomID: UInt64? = nil

    var body: some View {
        if let url = ServerInvite.shareURL(address: address, roomID: roomID) {
            let title: LocalizedStringKey = roomID == nil ? "Copy server invite link" : "Copy room invite link"
            Button(title, systemImage: "link") { Self.copy(url) }
        }
    }

    static func copy(_ url: URL) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        #else
        UIPasteboard.general.string = url.absoluteString
        #endif
    }
}
