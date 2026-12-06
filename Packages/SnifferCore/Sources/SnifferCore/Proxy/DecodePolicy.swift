import Foundation

/// Which HTTPS hosts Sniffer decodes. Everything else passes through as an opaque tunnel.
public struct DecodePolicy: Sendable, Codable, Hashable {
    /// Decode every host except `excluded`.
    public var decodeAll: Bool
    /// Hosts to decode when `decodeAll` is off: `api.example.com` or `*.example.com` (the domain and its subdomains).
    public var hosts: [String]
    /// Never decoded, even with `decodeAll`: services that pin certificates and break when decoded.
    public var excluded: [String]

    public static let appleDomains = [
        "*.apple.com", "*.icloud.com", "*.icloud-content.com", "*.mzstatic.com", "*.apple-cloudkit.com",
        "*.cdn-apple.com", "*.itunes.com", "*.apple.news", "*.push.apple.com", "*.aaplimg.com",
    ]

    public init(decodeAll: Bool = false, hosts: [String] = [], excluded: [String] = DecodePolicy.appleDomains) {
        self.decodeAll = decodeAll
        self.hosts = hosts
        self.excluded = excluded
    }

    public func shouldDecode(_ host: String) -> Bool {
        let host = host.lowercased()
        if excluded.contains(where: { Self.matches(host, pattern: $0) }) { return false }
        return decodeAll || hosts.contains { Self.matches(host, pattern: $0) }
    }

    public static func matches(_ host: String, pattern: String) -> Bool {
        let pattern = pattern.lowercased().trimmingCharacters(in: .whitespaces)
        if pattern == "*" { return true }
        if pattern.hasPrefix("*.") {
            let domain = String(pattern.dropFirst(2))
            return host == domain || host.hasSuffix("." + domain)
        }
        return host == pattern
    }
}
