import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ServerInviteCopyButton: View {
    let address: String
    var channelID: UInt64? = nil

    var body: some View {
        if let url = ServerInvite.shareURL(address: address, channelID: channelID) {
            let title: LocalizedStringKey = channelID == nil ? "Copy server invite link" : "Copy channel invite link"
            Button(title, systemImage: "link") {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                #else
                UIPasteboard.general.string = url.absoluteString
                #endif
            }
        }
    }
}
