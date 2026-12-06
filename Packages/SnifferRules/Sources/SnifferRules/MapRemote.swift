import Foundation

/// URL rewriting for Map Remote rules. See `MapRemoteConfig` for the rules.
public enum MapRemote {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case emptyDestination
        case invalidDestination(String)
        case unsupportedScheme(String)

        public var description: String {
            switch self {
            case .emptyDestination: "Destination is empty"
            case .invalidDestination(let d): "Destination is not a valid URL: \(d)"
            case .unsupportedScheme(let s): "Destination must be http or https, not \(s)"
            }
        }
    }

    /// The parsed destination.
    struct Target: Equatable {
        /// `nil` when the destination has no scheme (keep the request's).
        var scheme: String?
        var host: String
        var port: Int?
        /// Percent-encoded, without a trailing `/` when used as a prefix.
        var path: String
        var query: String?
    }

    /// Parses a destination such as `http://localhost:3000`, `staging.x.com/v2` or `https://10.0.0.5:8443/api?debug=1`.
    static func parse(_ destination: String) throws -> Target {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.emptyDestination }
        let schemeMatch = trimmed.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression)
        let hasScheme = schemeMatch != nil
        if let schemeMatch {
            let given = trimmed[schemeMatch].dropLast(3).lowercased()
            guard given == "http" || given == "https" else { throw Failure.unsupportedScheme(given) }
        }
        let candidate = hasScheme ? trimmed : "http://" + trimmed
        guard let components = URLComponents(string: candidate),
              let rawHost = components.host, !rawHost.isEmpty,
              components.user == nil, components.password == nil,
              !trimmed.contains(where: { $0.isWhitespace }) else {
            throw Failure.invalidDestination(trimmed)
        }
        let scheme = components.scheme?.lowercased() ?? "http"
        guard scheme == "http" || scheme == "https" else { throw Failure.unsupportedScheme(scheme) }
        if let port = components.port, !(1...65535).contains(port) { throw Failure.invalidDestination(trimmed) }
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let query = components.percentEncodedQuery.flatMap { $0.isEmpty ? nil : $0 }
        return Target(scheme: hasScheme ? scheme : nil, host: host, port: components.port, path: path, query: query)
    }

    /// Checks a destination without applying it.
    public static func validate(_ destination: String) throws {
        _ = try parse(destination)
    }

    /// The request sent to the destination. `Host` follows the new host and port.
    public static func apply(_ config: MapRemoteConfig, to request: RuleRequest) throws -> RuleRequest {
        let target = try parse(config.destination)
        guard let original = URLComponents(string: request.url), let originalHost = original.host else {
            throw Failure.invalidDestination(request.url)
        }
        let originalScheme = original.scheme?.lowercased() ?? "http"
        let scheme = target.scheme ?? originalScheme
        let defaultPort = scheme == "https" ? 443 : 80
        let sameServer = scheme == originalScheme && target.host == originalHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let port: Int? = target.port ?? (sameServer ? original.port : nil)
        let effectivePort = port == defaultPort ? nil : port

        let originalPath = original.percentEncodedPath.isEmpty ? "/" : original.percentEncodedPath
        var path: String
        if config.preservePath {
            path = target.path + originalPath
        } else {
            path = target.path.isEmpty ? "/" : target.path
        }
        if !path.hasPrefix("/") { path = "/" + path }

        var queryParts: [String] = []
        if let q = target.query { queryParts.append(q) }
        if config.preserveQuery, let q = original.percentEncodedQuery, !q.isEmpty { queryParts.append(q) }

        let hostPart = target.host.contains(":") ? "[\(target.host)]" : target.host
        let authority = hostPart + (effectivePort.map { ":\($0)" } ?? "")
        var url = "\(scheme)://\(authority)\(path)"
        if !queryParts.isEmpty { url += "?" + queryParts.joined(separator: "&") }
        if let fragment = original.percentEncodedFragment { url += "#" + fragment }

        var rewritten = request
        rewritten.url = url
        var replaced = false
        rewritten.headers = request.headers.compactMap { header in
            guard header.name.caseInsensitiveCompare("Host") == .orderedSame else { return header }
            if replaced { return nil }
            replaced = true
            return RuleHeader(name: header.name, value: authority)
        }
        if !replaced { rewritten.headers.insert(RuleHeader(name: "Host", value: authority), at: 0) }
        return rewritten
    }
}
