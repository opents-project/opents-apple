import Foundation
import Network

struct ServerInvite {
    private static let scheme = "ts3server"
    private static let hostCharacters = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
    static let schemes: Set<String> = [scheme, "tsserver"]

    let address: String
    let nickname: String?
    let serverPassword: String
    let defaultChannel: String
    let channelPassword: String
    let privilegeKey: String?

    static func matches(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = text.firstIndex(of: ":") else { return false }
        let prefix = text[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        guard schemes.contains(prefix.lowercased()) else { return false }
        // A server may also use the scheme name as its ordinary hostname.
        return !isDecimal(text[text.index(after: colon)...])
    }

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.removingPercentEncoding != nil,
              let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), Self.schemes.contains(scheme),
              let authorityStart = text.range(of: "://")?.upperBound,
              !text[authorityStart...].prefix(while: { !"/?#".contains($0) }).hasSuffix(":"),
              let host = Self.serverHost(components),
              let fields = Self.inviteFields(components.queryItems ?? []) else { return nil }

        var port = components.port
        if let value = fields["port"] {
            guard let queryPort = Self.positiveNumber(value, as: UInt16.self) else { return nil }
            port = Int(queryPort)
        }
        // TeamSpeak gives cid precedence over the named channel. The TS3 handshake encodes a
        // channel ID as /<id>, which is also accepted by the ordinary Default channel field.
        let channel: String
        if let value = fields["cid"] {
            guard let id = Self.positiveNumber(value, as: UInt64.self) else { return nil }
            channel = "/\(id)"
        } else {
            channel = fields["channel"] ?? String(components.path.dropFirst())
        }
        guard channel.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }

        address = host + (port.map { ":\($0)" } ?? "")
        nickname = fields["nickname"].flatMap { $0.isEmpty ? nil : $0 }
        serverPassword = fields["password"] ?? ""
        defaultChannel = channel
        channelPassword = channel.isEmpty ? "" : fields["channelpassword"] ?? ""
        if let token = fields["token"], !token.isEmpty {
            guard !token.contains(where: \.isWhitespace) else { return nil }
            privilegeKey = token
        } else {
            privilegeKey = nil
        }
    }

    static func shareURL(address: String, channelID: UInt64? = nil) -> URL? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let authority: String
        if IPv6Address(address) != nil {
            authority = "[\(address.replacingOccurrences(of: "%", with: "%25"))]"
        } else {
            authority = address
        }
        guard var components = URLComponents(string: "\(scheme)://\(authority)"),
              components.path.isEmpty, components.query == nil, !authority.hasSuffix(":"),
              serverHost(components) != nil else { return nil }
        if let channelID {
            guard channelID != 0 else { return nil }
            components.queryItems = [URLQueryItem(name: "cid", value: String(channelID))]
        }
        return components.url
    }

    private static func serverHost(_ components: URLComponents) -> String? {
        guard components.user == nil, components.password == nil, components.fragment == nil,
              components.rangeOfPort == nil || (1...65_535).contains(components.port ?? 0),
              let host = components.host, !host.isEmpty else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            let literal = String(host.dropFirst().dropLast())
            return IPv6Address(literal) == nil ? nil : host
        }
        guard let asciiHost = components.url?.host(), !asciiHost.isEmpty,
              asciiHost.unicodeScalars.allSatisfy(hostCharacters.contains) else { return nil }
        return asciiHost
    }

    private static func inviteFields(_ items: [URLQueryItem]) -> [String: String]? {
        let recognized: Set<String> = ["port", "nickname", "password", "channel", "cid", "channelpassword", "token"]
        var fields: [String: String] = [:]
        for item in items {
            let key = item.name.lowercased()
            guard recognized.contains(key) else { continue }
            let value = item.value ?? ""
            guard fields[key] == nil,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            fields[key] = value
        }
        return fields
    }

    private static func positiveNumber<T: FixedWidthInteger>(_ value: String, as _: T.Type) -> T? {
        guard isDecimal(value), let number = T(value), number > 0 else { return nil }
        return number
    }

    private static func isDecimal(_ value: some StringProtocol) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }
}
