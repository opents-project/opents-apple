import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ServerInviteCopyButton: View {
    let address: String
    var room: Room? = nil
    let perform: (URL) -> Void

    var body: some View {
        if let url = ServerInvite.shareURL(address: address, roomID: room?.id) {
            if let room {
                Button("Copy room invite · \(room.name)", systemImage: "link") { perform(url) }
            } else {
                Button("Copy server invite link", systemImage: "link") { perform(url) }
            }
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
