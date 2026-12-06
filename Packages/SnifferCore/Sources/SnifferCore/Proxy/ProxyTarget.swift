import Foundation

/// Where a proxied request goes, parsed from an absolute-form URI (`http://host:port/path?q`)
/// or a CONNECT authority (`host:port`).
struct ProxyTarget: Equatable, Sendable {
    var host: String
    var port: Int
    /// Origin-form request target sent upstream: path plus query, never empty. Kept byte-for-byte (no re-encoding).
    var path: String

    /// Value for the `Host` header: port only when it is not the scheme default.
    var hostHeader: String {
        let shownHost = host.contains(":") ? "[\(host)]" : host
        return port == 80 ? shownHost : "\(shownHost):\(port)"
    }

    /// Parses `http://user@host:port/path?query#fragment`. Only the `http` scheme is accepted:
    /// HTTPS arrives as CONNECT.
    init?(absoluteURI uri: String) {
        guard let schemeEnd = uri.range(of: "://") else { return nil }
        guard uri[..<schemeEnd.lowerBound].lowercased() == "http" else { return nil }
        let rest = uri[schemeEnd.upperBound...]
        let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        guard let (host, port) = ProxyTarget.parseAuthority(String(rest[..<authorityEnd]), defaultPort: 80) else {
            return nil
        }
        var path = String(rest[authorityEnd...])
        if let hash = path.firstIndex(of: "#") { path = String(path[..<hash]) }
        if path.isEmpty || path.first == "?" { path = "/" + path }
        self.host = host
        self.port = port
        self.path = path
    }

    /// Parses a CONNECT target: `host:port`, `[v6]:port`. The port is required.
    init?(connectAuthority authority: String) {
        guard let (host, port) = ProxyTarget.parseAuthority(authority, defaultPort: nil) else { return nil }
        self.host = host
        self.port = port
        self.path = ""
    }

    private static func parseAuthority(_ raw: String, defaultPort: Int?) -> (String, Int)? {
        var authority = Substring(raw)
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        guard !authority.isEmpty else { return nil }

        let host: Substring
        var portText: Substring?
        if authority.first == "[" {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = authority[authority.index(after: authority.startIndex)..<close]
            let after = authority[authority.index(after: close)...]
            if after.first == ":" { portText = after.dropFirst() } else if !after.isEmpty { return nil }
        } else if let colon = authority.lastIndex(of: ":") {
            host = authority[..<colon]
            portText = authority[authority.index(after: colon)...]
        } else {
            host = authority
        }

        guard !host.isEmpty, !host.contains(where: { $0 == " " || $0 == "/" }) else { return nil }
        let port: Int
        if let portText {
            guard let value = Int(portText), (1...65535).contains(value) else { return nil }
            port = value
        } else if let defaultPort {
            port = defaultPort
        } else {
            return nil
        }
        return (String(host).lowercased(), port)
    }
}
