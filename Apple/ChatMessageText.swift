import Foundation
import Network

enum ChatMessageText {
    // Recognize explicit web addresses in prose. Keep punctuation that can be part of a URL
    // until the end of the candidate. A TeamSpeak [URL] closing tag or a comma or semicolon
    // before another URL ends the candidate.
    private static let candidates = try? NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9+./_?@=%#-])https?://(?:(?![,;]https?://|\[/url\])[^\s<>"«»“”‘’〈〉《》「」『』【】（）｛｝，。；、：！？])+"#
    )
    private static let schemePrefix = try? NSRegularExpression(pattern: #"(?i)^[\[({<'"«“‘]*([a-z][a-z0-9+.-]*):"#)
    private static let invalidEscape = try? NSRegularExpression(pattern: #"%(?![0-9a-fA-F]{2})"#)
    private static let closingBrackets: [Character: Character] = [")": "(", "]": "[", "}": "{"]
    private static let sentenceEnd: Set<Character> = [".", ",", ";", "!", "?", "'"]
    private static let hostCharacters = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")

    static func attributed(_ message: String) -> AttributedString {
        var result = AttributedString(message)
        guard message.range(of: "://") != nil, let candidates else { return result }

        for match in candidates.matches(in: message, range: NSRange(message.startIndex..., in: message)) {
            guard let matched = Range(match.range, in: message),
                  !isWithinNonWebAddress(message[..<matched.lowerBound]) else { continue }
            let range = trimmingProse(from: matched, in: message)
            guard let url = webURL(String(message[range])),
                  let start = AttributedString.Index(range.lowerBound, within: result),
                  let end = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[start..<end].link = url
        }
        return result
    }

    private static func isWithinNonWebAddress(_ prefix: Substring) -> Bool {
        let word = String(prefix.reversed().prefix { !$0.isWhitespace }.reversed())
        guard let match = schemePrefix?.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)),
              let range = Range(match.range(at: 1), in: word) else { return false }
        let scheme = word[range].lowercased()
        return scheme != "http" && scheme != "https"
    }

    private static func trimmingProse(from range: Range<String.Index>, in message: String) -> Range<String.Index> {
        let start = range.lowerBound
        var excessClosers: [Character: Int] = [:]
        for (close, open) in closingBrackets {
            excessClosers[close] = message[range].reduce(0) { count, character in
                count + (character == close ? 1 : 0) - (character == open ? 1 : 0)
            }
        }
        var end = range.upperBound
        while end > start {
            let index = message.index(before: end)
            let character = message[index]
            if !sentenceEnd.contains(character) {
                guard excessClosers[character, default: 0] > 0 else { break }
                excessClosers[character, default: 0] -= 1
            }
            end = index
        }
        return start..<end
    }

    private static func webURL(_ text: String) -> URL? {
        guard !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !text.contains("\\"),
              invalidEscape?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil,
              let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let authorityStart = text.range(of: "://")?.upperBound,
              !text[authorityStart...].prefix(while: { !"/?#".contains($0) }).hasSuffix(":"),
              components.user == nil, components.password == nil,
              components.rangeOfPort == nil || (1...65_535).contains(components.port ?? 0),
              let host = components.encodedHost, let url = components.url else { return nil }

        if host.hasPrefix("["), host.hasSuffix("]") {
            guard let literal = host.dropFirst().dropLast().removingPercentEncoding,
                  IPv6Address(literal) != nil else { return nil }
        } else {
            let hostname = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !hostname.isEmpty, hostname.unicodeScalars.allSatisfy(hostCharacters.contains),
                  hostname.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      !label.isEmpty && label.first != "-" && label.last != "-"
                  }) else { return nil }
        }
        return url
    }
}
