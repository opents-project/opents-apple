import Foundation

@main
enum ServerInviteCheck {
    static func main() {
        let direct = ServerInvite(" ts3server://voice.example.org:9987 ")!
        precondition(direct.address == "voice.example.org:9987")
        precondition(direct.nickname == nil && direct.defaultChannel.isEmpty && direct.serverPassword.isEmpty)
        precondition(direct.privilegeKey == nil)

        let invite = ServerInvite(
            "TS3SERVER://voice.example.org?port=10003&nickname=%E6%9C%8B%E5%8F%8B+1"
                + "&password=a%2Bb%26c&channel=%E5%A4%A7%E5%8E%85%2F%E8%81%8A%E5%A4%A9"
                + "&channelpassword=%20a%20&token=a+%2Fb%2B%3D&addbookmark=ignored"
        )!
        precondition(invite.address == "voice.example.org:10003" && invite.nickname == "朋友+1")
        precondition(invite.serverPassword == "a+b&c" && invite.defaultChannel == "大厅/聊天")
        precondition(invite.channelPassword == " a " && invite.privilegeKey == "a+/b+=")
        precondition(ServerInvite("ts3server://voice.example.org?token=")?.privilegeKey == nil)

        let path = ServerInvite("tsserver://[2001:db8::1]/%E5%A4%A7%E5%8E%85/%E8%81%8A%E5%A4%A9")!
        precondition(path.address == "[2001:db8::1]" && path.defaultChannel == "大厅/聊天")
        let byID = ServerInvite("ts3server://[2001:db8::1]:9987?port=9000&channel=old&cid=123")!
        precondition(byID.address == "[2001:db8::1]:9000" && byID.defaultChannel == "/123")
        precondition(ServerInvite("ts3server://名字.example")?.address == "xn--eqro3o.example")
        precondition(ServerInvite("ts3server://voice.example.org/")?.defaultChannel.isEmpty == true)
        precondition(ServerInvite("ts3server://voice.example.org?channelpassword=ignored")?.channelPassword == "")
        precondition(ServerInvite.matches(" TS3SERVER:") && !ServerInvite.matches("voice.example.org:9987"))
        precondition(!ServerInvite.matches(" ts3server:9987 ") && !ServerInvite.matches("tsserver:9987"))

        for invalid in [
            "https://voice.example.org", "ts3server:voice.example.org", "ts3server://",
            "ts3server://alice:password@voice.example.org", "ts3server://voice.example.org#frag",
            "ts3server://voice.example.org:", "ts3server://voice.example.org:65536",
            "ts3server://voice.example.org:999999999999999999999",
            "ts3server://voice.example.org:65536?port=9987",
            "ts3server://voice.example.org?port=0", "ts3server://voice.example.org?port=-1",
            "ts3server://voice.example.org?port=9000&PORT=9001",
            "ts3server://voice.example.org?cid=0", "ts3server://voice.example.org?cid=18446744073709551616",
            "ts3server://voice.example.org?nickname=%zz", "ts3server://voice.example.org?nickname=%FF",
            "ts3server://voice.example.org?channel=%00%0A", "ts3server://[not-ipv6]",
            "ts3server://voice.example.org?token=a&TOKEN=b",
            "ts3server://voice.example.org?token=a%20b",
            "ts3server://voice.example.org?token=a%0Ab"
        ] {
            precondition(ServerInvite(invalid) == nil, "Accepted an invalid test URL")
        }

        let serverURL = ServerInvite.shareURL(address: "voice.example.org:10001")!
        precondition(serverURL.absoluteString == "ts3server://voice.example.org:10001")
        let roomURL = ServerInvite.shareURL(address: "[2001:db8::1]:10001", channelID: UInt64.max)!
        let components = URLComponents(url: roomURL, resolvingAgainstBaseURL: false)!
        precondition(components.queryItems == [URLQueryItem(name: "cid", value: String(UInt64.max))])
        precondition(ServerInvite(roomURL.absoluteString)?.defaultChannel == "/18446744073709551615")
        precondition(ServerInvite.shareURL(address: "2001:db8::1")?.absoluteString == "ts3server://[2001:db8::1]")
        precondition(ServerInvite.shareURL(address: "alice:secret@voice.example.org") == nil)
        precondition(ServerInvite.shareURL(address: "voice.example.org?password=secret") == nil)
        precondition(ServerInvite.shareURL(address: "voice.example.org#frag") == nil)
        precondition(ServerInvite.shareURL(address: "voice.example.org:999999999999999999999") == nil)
        print("PASS: TS3 invite fields, CID precedence, Unicode, IPv6, invalid inputs, and credential-free links")
    }
}
