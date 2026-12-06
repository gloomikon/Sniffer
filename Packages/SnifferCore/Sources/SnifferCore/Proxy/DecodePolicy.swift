import Foundation

/// Which HTTPS traffic Sniffer decodes. Everything else passes through as an opaque tunnel.
public struct DecodePolicy: Sendable, Codable, Hashable {
    /// Decode every host except `excluded`.
    public var decodeAll: Bool
    /// Hosts to decode when `decodeAll` is off: `api.example.com` or `*.example.com` (the domain and its subdomains).
    public var hosts: [String]
    /// Client apps whose every host is decoded (except `excluded`), by `Client.decodeKey`: a bundle identifier,
    /// or an executable path for processes outside an app bundle.
    public var apps: [String]
    /// Never decoded, even with `decodeAll` or a listed app: services that pin certificates and break when decoded.
    public var excluded: [String]

    public static let appleDomains = [
        "*.apple.com", "*.icloud.com", "*.icloud-content.com", "*.mzstatic.com", "*.apple-cloudkit.com",
        "*.cdn-apple.com", "*.itunes.com", "*.apple.news", "*.push.apple.com", "*.aaplimg.com",
    ]

    public init(
        decodeAll: Bool = false,
        hosts: [String] = [],
        apps: [String] = [],
        excluded: [String] = DecodePolicy.appleDomains
    ) {
        self.decodeAll = decodeAll
        self.hosts = hosts
        self.apps = apps
        self.excluded = excluded
    }

    private enum CodingKeys: String, CodingKey {
        case decodeAll, hosts, apps, excluded
    }

    /// Policies saved before `apps` existed decode with no apps.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decodeAll = try container.decodeIfPresent(Bool.self, forKey: .decodeAll) ?? false
        hosts = try container.decodeIfPresent([String].self, forKey: .hosts) ?? []
        apps = try container.decodeIfPresent([String].self, forKey: .apps) ?? []
        excluded = try container.decodeIfPresent([String].self, forKey: .excluded) ?? Self.appleDomains
    }

    /// Host-only decision: `decodeAll` or a listed host (never for excluded hosts). Ignores `apps`.
    public func shouldDecode(_ host: String) -> Bool {
        shouldDecode(host: host, client: nil)
    }

    /// Excluded hosts always win; then `decodeAll`, a listed host, or a listed client app.
    public func shouldDecode(host: String, client: Client?) -> Bool {
        let host = host.lowercased()
        if isExcluded(host) { return false }
        if decodeAll || hosts.contains(where: { Self.matches(host, pattern: $0) }) { return true }
        guard let client else { return false }
        return decodes(app: client)
    }

    /// Whether the client's app is on the list (whatever the host).
    public func decodes(app client: Client) -> Bool {
        apps.contains(client.decodeKey)
    }

    public func isExcluded(_ host: String) -> Bool {
        let host = host.lowercased()
        return excluded.contains { Self.matches(host, pattern: $0) }
    }

    /// Whether knowing the client could change the decision for `host`: some apps are listed and the host is
    /// neither excluded nor decoded on its own. The proxy waits for the client only in that case.
    public func decisionDependsOnClient(host: String) -> Bool {
        !apps.isEmpty && !isExcluded(host) && !shouldDecode(host)
    }

    /// `host` and `pattern` match case-insensitively; a trailing dot (`icloud.com.`, a fully qualified name)
    /// is ignored on both, so it can't slip past `excluded`.
    public static func matches(_ host: String, pattern: String) -> Bool {
        let host = normalized(host)
        let pattern = normalized(pattern.trimmingCharacters(in: .whitespaces))
        if pattern == "*" { return true }
        if pattern.hasPrefix("*.") {
            let domain = String(pattern.dropFirst(2))
            return host == domain || host.hasSuffix("." + domain)
        }
        return host == pattern
    }

    private static func normalized(_ name: String) -> String {
        var name = name.lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }
}
