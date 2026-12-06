import Foundation

/// Compiled URL pattern + optional method filter.
///
/// Wildcard patterns:
/// - `*` matches any run of characters (including `/`), `?` matches one character,
///   `\` escapes the next character (`\*`, `\?`).
/// - Without a scheme (`api.x.com/v1/*`) the pattern matches both http and https.
/// - Without a query the pattern matches URLs with any query (or none). A pattern has a
///   query when it contains a `?` followed later by `=` (`api.x.com/search?q=*`); that `?`
///   is the literal query separator and the pattern is matched against the URL with its query.
/// - Scheme and host are case-insensitive; default ports (`:80` for http, `:443` for https)
///   are ignored; the fragment is ignored. The whole URL must match (anchored).
///
/// Regex patterns: `NSRegularExpression` searched in the full URL as given (not anchored
/// unless the pattern uses `^` / `$`).
public struct RuleMatcher: Sendable {
    public let pattern: String
    public let kind: PatternKind
    public let method: String?

    private let regex: RegexBox
    private let includeScheme: Bool
    private let includeQuery: Bool
    private let patternHasPath: Bool

    public enum MatcherError: Error, CustomStringConvertible {
        case emptyPattern
        case invalidRegex(String)

        public var description: String {
            switch self {
            case .emptyPattern: "Pattern is empty"
            case .invalidRegex(let message): "Invalid regular expression: \(message)"
            }
        }
    }

    public init(pattern: String, kind: PatternKind, method: String? = nil) throws {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MatcherError.emptyPattern }
        self.pattern = trimmed
        self.kind = kind
        let m = method?.trimmingCharacters(in: .whitespaces).uppercased()
        self.method = (m == nil || m == "" || m == "*" || m == "ANY") ? nil : m

        switch kind {
        case .regex:
            do {
                regex = RegexBox(try NSRegularExpression(pattern: trimmed, options: []))
            } catch {
                throw MatcherError.invalidRegex(error.localizedDescription)
            }
            includeScheme = true
            includeQuery = true
            patternHasPath = true
        case .wildcard:
            let compiled = Self.compileWildcard(trimmed)
            do {
                regex = RegexBox(try NSRegularExpression(pattern: compiled.regex, options: [.dotMatchesLineSeparators]))
            } catch {
                throw MatcherError.invalidRegex(error.localizedDescription)
            }
            includeScheme = compiled.hasScheme
            includeQuery = compiled.hasQuery
            patternHasPath = compiled.hasPath
        }
    }

    public init(rule: Rule) throws {
        try self.init(pattern: rule.pattern, kind: rule.patternKind, method: rule.method)
    }

    public func matches(method: String, url: String) -> Bool {
        if let wanted = self.method, wanted != method.uppercased() { return false }
        switch kind {
        case .regex:
            return regex.value.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        case .wildcard:
            let parts = URLParts(url)
            var subject = includeScheme ? "\(parts.scheme)://" : ""
            subject += parts.authority + parts.path
            if includeQuery, let query = parts.query { subject += "?" + query }
            if fullMatch(subject) { return true }
            // `api.x.com` should match `https://api.x.com/`.
            if !patternHasPath, parts.path == "/", parts.query == nil || !includeQuery {
                var bare = includeScheme ? "\(parts.scheme)://" : ""
                bare += parts.authority
                return fullMatch(bare)
            }
            return false
        }
    }

    public func matches(_ request: RuleRequest) -> Bool {
        matches(method: request.method, url: request.url)
    }

    private func fullMatch(_ s: String) -> Bool {
        regex.value.firstMatch(in: s, options: [.anchored], range: NSRange(s.startIndex..., in: s)).map {
            $0.range.length == (s as NSString).length
        } ?? false
    }

    // MARK: Wildcard compilation

    private struct CompiledWildcard {
        var regex: String
        var hasScheme: Bool
        var hasQuery: Bool
        var hasPath: Bool
    }

    private static func compileWildcard(_ pattern: String) -> CompiledWildcard {
        let chars = Array(pattern)

        // Scheme: `<letters or wildcards>://` at the start.
        var hasScheme = false
        var authorityStart = 0
        if let range = pattern.range(of: "://") {
            let scheme = pattern[..<range.lowerBound]
            if !scheme.isEmpty, scheme.allSatisfy({ $0.isLetter || $0 == "*" || $0 == "?" || $0 == "+" || $0 == "." || $0 == "-" }) {
                hasScheme = true
                authorityStart = pattern.distance(from: pattern.startIndex, to: range.upperBound)
            }
        }

        // Query separator: first unescaped `?` that is followed later by `=`.
        var queryIndex: Int?
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == "?", i >= authorityStart, chars[(i + 1)...].contains("=") {
                queryIndex = i
                break
            }
            i += 1
        }

        // Authority ends at the first `/` (or the query, or the end).
        var authorityEnd = chars.count
        if let slash = chars[authorityStart...].firstIndex(of: "/") { authorityEnd = slash }
        if let q = queryIndex, q < authorityEnd { authorityEnd = q }
        let hasPath = authorityEnd < chars.count && chars[authorityEnd] == "/"

        var regex = ""
        i = 0
        while i < chars.count {
            var c = chars[i]
            let lowercase = i < authorityEnd
            if c == "\\", i + 1 < chars.count {
                i += 1
                c = chars[i]
                regex += NSRegularExpression.escapedPattern(for: String(lowercase ? Character(c.lowercased()) : c))
            } else if i == queryIndex {
                regex += "\\?"
            } else if c == "*" {
                regex += ".*"
            } else if c == "?" {
                regex += "."
            } else {
                let s = lowercase ? c.lowercased() : String(c)
                regex += NSRegularExpression.escapedPattern(for: s)
            }
            i += 1
        }
        if hasScheme {
            // Default ports in the pattern are dropped like in the URL.
            regex = regex.replacingOccurrences(of: "^(http://[^/]*):80(?=/|$)", with: "$1", options: .regularExpression)
            regex = regex.replacingOccurrences(of: "^(https://[^/]*):443(?=/|$)", with: "$1", options: .regularExpression)
        }
        return CompiledWildcard(regex: regex, hasScheme: hasScheme, hasQuery: queryIndex != nil, hasPath: hasPath)
    }
}

/// Lightweight, forgiving URL split used for matching.
struct URLParts {
    var scheme: String
    var authority: String
    var path: String
    var query: String?

    init(_ url: String) {
        var rest = Substring(url)
        if let hash = rest.firstIndex(of: "#") { rest = rest[..<hash] }
        if let sep = rest.range(of: "://") {
            scheme = rest[..<sep.lowerBound].lowercased()
            rest = rest[sep.upperBound...]
        } else {
            scheme = "http"
        }
        let authEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? rest.endIndex
        var authority = rest[..<authEnd].lowercased()
        if scheme == "http", authority.hasSuffix(":80") { authority.removeLast(3) }
        if scheme == "https", authority.hasSuffix(":443") { authority.removeLast(4) }
        self.authority = authority
        rest = rest[authEnd...]
        if let q = rest.firstIndex(of: "?") {
            path = String(rest[..<q])
            query = String(rest[rest.index(after: q)...])
        } else {
            path = String(rest)
            query = nil
        }
        if path.isEmpty { path = "/" }
    }
}

/// `NSRegularExpression` is immutable and documented as thread-safe.
struct RegexBox: @unchecked Sendable {
    let value: NSRegularExpression
    init(_ value: NSRegularExpression) { self.value = value }
}
