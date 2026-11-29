import Foundation

@main
enum ChatMessageTextCheck {
    struct Link: Equatable {
        let label: String
        let url: String

        init(_ label: String, _ url: String? = nil) {
            self.label = label
            self.url = url ?? label
        }
    }

    static func main() {
        check(
            "去看（https://例子.测试/中文?q=茶#章节），下一行\n连起来https://example.org/🎧。",
            Link("https://例子.测试/中文?q=茶#章节", "https://xn--fsqu00a.xn--0zwm56d/%E4%B8%AD%E6%96%87?q=%E8%8C%B6#%E7%AB%A0%E8%8A%82"),
            Link("https://example.org/🎧", "https://example.org/%F0%9F%8E%A7")
        )
        check(
            "Read (https://example.org/a(b)). Then \"http://[2001:db8::1]:8080/?q=hi\"!",
            Link("https://example.org/a(b)"), Link("http://[2001:db8::1]:8080/?q=hi")
        )
        check("HTTP://localhost:8080/", Link("HTTP://localhost:8080/"))
        check(
            "https://one.example/a,b,https://two.example/path;http://three.example/?q=two#section",
            Link("https://one.example/a,b"), Link("https://two.example/path"),
            Link("http://three.example/?q=two#section")
        )
        check("[URL]https://example.org/path?x=1&y=2[/URL][url]http://example.net[/url]",
              Link("https://example.org/path?x=1&y=2"), Link("http://example.net"))
        check("**literal** [click here](https://example.org/) e\u{0301}", Link("https://example.org/"))
        check("http://:bad https://example.org/ok http:// https://example.net/next",
              Link("https://example.org/ok"), Link("https://example.net/next"))

        for text in [
            "example.org www.example.org alice@example.org",
            "file:///etc/hosts ftp://example.org ts3server://voice.example.org?cid=5",
            "javascript:https://example.org JavaScript:(https://example.org)",
            "data:text/html,<https://example.org> custom-x:_(http://example.net)",
            "tsserver://voice.example.org?nickname=https://example.org/",
            "[URL=https://example.org/]arbitrary label[/URL]",
            "nothttps://example.org https:///only-a-path https://",
            "https://user:password@example.org/ http://safe.example@destination.example/",
            "https://\u{202E}example.org/ https://exa%00mple.org/ https://example.org/a%zz",
            "http://example..org http://- http://[not-ipv6] https://example.org:65536/ https://example.org:/",
            "http://http://example.org https://good.example\\@destination.example/"
        ] {
            check(text)
        }
        print("PASS: chat link ranges, original Unicode text, TS3 tags, punctuation, and rejected URLs")
    }

    private static func check(_ text: String, _ expected: Link...) {
        let attributed = ChatMessageText.attributed(text)
        precondition(Array(String(attributed.characters).utf8) == Array(text.utf8), "Changed message text: \(text)")
        let actual = attributed.runs.compactMap { run -> Link? in
            guard let url = run.link else { return nil }
            return Link(String(attributed[run.range].characters), url.absoluteString)
        }
        precondition(actual == expected, "Unexpected link ranges for \(text): \(actual)")
    }
}
