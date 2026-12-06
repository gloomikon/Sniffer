import Foundation

/// Compiled URL pattern + optional method filter.
///
/// Wildcard patterns:
/// - `*` matches any run of characters, `?` matches one character, `\` escapes the next
///   character (`\*`, `\?`). In the scheme and host part `*` and `?` never match `/` or `?`
///   (`*.x.com` does not match `https://evil.com/a.x.com`); in the path and query they match
///   anything. A host-only pattern ending in `*` (`*`, `https://*`, `api.x.com*`) matches any rest.
/// - Without a scheme (`api.x.com/v1/*`) the pattern matches both http and https.
/// - Without a query the pattern matches URLs with any query (or none). A `?` is the literal
///   query separator when the next `=` after it comes before any `/` (`api.x.com/search?q=*`,
///   but not `api.x.com/v?/items`); the pattern is then matched against the URL with its query.
/// - Scheme and host are case-insensitive; default ports (`:80` for http, `:443` for https) are
///   ignored in the URL and in the pattern; the fragment is ignored. The whole URL must match.
///
/// Regex patterns: `NSRegularExpression` searched in the full URL as given (not anchored
/// unless the pattern uses `^` / `$`). Patterns with nested unbounded quantifiers
/// (`(a+)+`, `(\w+/)*`) are rejected.
///
/// Matching is time-bounded: only the first 8 KB of a URL are matched, and a match that runs
/// longer than 50 ms is stopped and counts as no match (`evaluate` reports `.timedOut`).
public struct RuleMatcher: Sendable {
    public let pattern: String
    public let kind: PatternKind
    public let method: String?

    private let regex: RegexBox
    private let includeScheme: Bool
    private let includeQuery: Bool
    private let patternHasPath: Bool

    /// Longest URL prefix matched, in UTF-16 units.
    static let maxSubjectLength = 8 * 1024
    /// Time budget for one `evaluate` call.
    static let matchTimeLimit: Duration = .milliseconds(50)

    public enum MatcherError: Error, CustomStringConvertible {
        case emptyPattern
        case invalidRegex(String)
        case unsafeRegex

        public var description: String {
            switch self {
            case .emptyPattern: "Pattern is empty"
            case .invalidRegex(let message): "Invalid regular expression: \(message)"
            case .unsafeRegex: "Regular expression has nested repetition like (a+)+ or (\\w+/)*, which can take forever to match; simplify it"
            }
        }
    }

    enum Evaluation: Sendable, Equatable {
        case match
        case noMatch
        case timedOut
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
            guard !Self.hasNestedQuantifier(trimmed) else { throw MatcherError.unsafeRegex }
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
        evaluate(method: method, url: url) == .match
    }

    public func matches(_ request: RuleRequest) -> Bool {
        matches(method: request.method, url: request.url)
    }

    func evaluate(_ request: RuleRequest) -> Evaluation {
        evaluate(method: request.method, url: request.url)
    }

    func evaluate(method: String, url: String) -> Evaluation {
        if let wanted = self.method, wanted != method.uppercased() { return .noMatch }
        let url = Self.capped(url)
        let deadline = ContinuousClock.now + Self.matchTimeLimit
        switch kind {
        case .regex:
            return search(url, deadline: deadline)
        case .wildcard:
            let parts = URLParts(url)
            var subject = includeScheme ? "\(parts.scheme)://" : ""
            subject += parts.authority + parts.path
            if includeQuery, let query = parts.query { subject += "?" + query }
            let first = search(subject, deadline: deadline)
            if first != .noMatch { return first }
            // `api.x.com` should match `https://api.x.com/`, `api.x.com?a=1` `https://api.x.com/?a=1`.
            if !patternHasPath, parts.path == "/" {
                var bare = includeScheme ? "\(parts.scheme)://" : ""
                bare += parts.authority
                if includeQuery, let query = parts.query { bare += "?" + query }
                return search(bare, deadline: deadline)
            }
            return .noMatch
        }
    }

    /// First match anywhere in `s` (wildcards are compiled with `\A...\z`), stopped at `deadline`.
    private func search(_ s: String, deadline: ContinuousClock.Instant) -> Evaluation {
        var result = Evaluation.noMatch
        let range = NSRange(location: 0, length: (s as NSString).length)
        regex.value.enumerateMatches(in: s, options: [.reportProgress], range: range) { match, _, stop in
            if match != nil {
                result = .match
                stop.pointee = true
            } else if ContinuousClock.now >= deadline {
                result = .timedOut
                stop.pointee = true
            }
        }
        return result
    }

    private static func capped(_ url: String) -> String {
        guard url.utf16.count > maxSubjectLength else { return url }
        var scalars = String.UnicodeScalarView()
        var length = 0
        for scalar in url.unicodeScalars {
            length += scalar.utf16.count
            if length > maxSubjectLength { break }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    // MARK: Regex safety

    /// `true` when a repeated group contains an unbounded repetition, e.g. `(a+)+`, `(\w+/)*`,
    /// `((ab)*c)+`. These backtrack exponentially on near-misses.
    static func hasNestedQuantifier(_ pattern: String) -> Bool {
        let c = Array(pattern)
        var groups: [Bool] = [] // per open group: contains an unbounded repetition
        var lastGroupHadRepeat: Bool? // the atom just before is a group (and its flag)
        var afterQuantifier = false
        var i = 0

        func markRepeat() {
            if !groups.isEmpty { groups[groups.count - 1] = true }
        }
        // `{n}`, `{n,}`, `{n,m}` at `i`: (isQuantifier, unbounded-ish, length)
        func brace(at i: Int) -> (Bool, Bool, Int)? {
            guard let close = c[i...].firstIndex(of: "}") else { return nil }
            let body = String(c[(i + 1)..<close])
            let parts = body.split(separator: ",", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), let low = Int(parts[0]) else { return nil }
            if parts.count == 1 { return (true, low > 10, close - i + 1) }
            if parts[1].isEmpty { return (true, true, close - i + 1) }
            guard let high = Int(parts[1]) else { return nil }
            return (true, high > 10, close - i + 1)
        }

        while i < c.count {
            let ch = c[i]
            if ch == "\\" {
                if i + 1 < c.count, c[i + 1] == "Q" {
                    // Literal run up to \E.
                    var j = i + 2
                    while j + 1 < c.count, !(c[j] == "\\" && c[j + 1] == "E") { j += 1 }
                    i = j + 2
                } else {
                    i += 2
                }
                lastGroupHadRepeat = nil
                afterQuantifier = false
                continue
            }
            switch ch {
            case "[":
                // Skip the class; `]` right after `[` or `[^` is literal.
                var j = i + 1
                if j < c.count, c[j] == "^" { j += 1 }
                if j < c.count, c[j] == "]" { j += 1 }
                while j < c.count, c[j] != "]" {
                    j += c[j] == "\\" ? 2 : 1
                }
                i = j + 1
                lastGroupHadRepeat = nil
                afterQuantifier = false
                continue
            case "(":
                groups.append(false)
                lastGroupHadRepeat = nil
                afterQuantifier = false
                // Skip `?:`, `?=`, `?<name>` etc. so their `?` is not read as a quantifier.
                if i + 1 < c.count, c[i + 1] == "?" { i += 2; continue }
            case ")":
                let inner = groups.popLast() ?? false
                if inner { markRepeat() }
                lastGroupHadRepeat = inner
                afterQuantifier = false
            case "*", "+":
                if afterQuantifier { afterQuantifier = false; break } // lazy / possessive modifier
                if lastGroupHadRepeat == true { return true }
                markRepeat()
                lastGroupHadRepeat = nil
                afterQuantifier = true
            case "?":
                lastGroupHadRepeat = nil
                afterQuantifier = !afterQuantifier
            case "{":
                if let (_, unbounded, length) = brace(at: i) {
                    if unbounded {
                        if lastGroupHadRepeat == true { return true }
                        markRepeat()
                    }
                    lastGroupHadRepeat = nil
                    afterQuantifier = true
                    i += length
                    continue
                }
                lastGroupHadRepeat = nil
                afterQuantifier = false
            default:
                lastGroupHadRepeat = nil
                afterQuantifier = false
            }
            i += 1
        }
        return false
    }

    // MARK: Wildcard compilation

    private struct CompiledWildcard {
        var regex: String
        var hasScheme: Bool
        var hasQuery: Bool
        var hasPath: Bool
    }

    private struct Layout {
        var scheme: String?
        var authorityStart: Int
        var authorityEnd: Int
        var queryIndex: Int?
        var hasPath: Bool
    }

    private static func layout(of chars: [Character]) -> Layout {
        // Scheme: `<letters or wildcards>://` at the start.
        var scheme: String?
        var authorityStart = 0
        let string = String(chars)
        if let range = string.range(of: "://") {
            let candidate = string[..<range.lowerBound]
            if !candidate.isEmpty, candidate.allSatisfy({ $0.isLetter || $0 == "*" || $0 == "?" || $0 == "+" || $0 == "." || $0 == "-" }) {
                scheme = String(candidate)
                authorityStart = candidate.count + 3
            }
        }

        // Query separator: first unescaped `?` whose next `=` comes before any `/`.
        var queryIndex: Int?
        var i = authorityStart
        scan: while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == "?" {
                var j = i + 1
                while j < chars.count {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "/" { break }
                    if chars[j] == "=" { queryIndex = i; break scan }
                    j += 1
                }
            }
            i += 1
        }

        // Authority ends at the first `/` (or the query, or the end).
        var authorityEnd = chars.count
        if authorityStart < chars.count, let slash = chars[authorityStart...].firstIndex(of: "/") { authorityEnd = slash }
        if let q = queryIndex, q < authorityEnd { authorityEnd = q }
        let hasPath = authorityEnd < chars.count && chars[authorityEnd] == "/"
        return Layout(scheme: scheme, authorityStart: authorityStart, authorityEnd: authorityEnd, queryIndex: queryIndex, hasPath: hasPath)
    }

    private static func compileWildcard(_ pattern: String) -> CompiledWildcard {
        var chars = Array(pattern)
        var layout = layout(of: chars)

        // Default ports are dropped from the pattern like from the URL. Without a scheme both are.
        let authority = String(chars[layout.authorityStart..<layout.authorityEnd])
        let scheme = layout.scheme?.lowercased()
        var strip = 0
        if authority.hasSuffix(":80"), scheme == nil || scheme == "http" { strip = 3 }
        if authority.hasSuffix(":443"), scheme == nil || scheme == "https" { strip = 4 }
        if strip > 0, authority.count > strip {
            chars.removeSubrange((layout.authorityEnd - strip)..<layout.authorityEnd)
            layout = Self.layout(of: chars)
        }

        let hostOnlyTail = !layout.hasPath && layout.queryIndex == nil ? layout.authorityEnd - 1 : -1
        var regex = "\\A(?:"
        var i = 0
        while i < chars.count {
            var c = chars[i]
            let inHost = i < layout.authorityEnd
            if c == "\\", i + 1 < chars.count {
                i += 1
                c = chars[i]
                regex += NSRegularExpression.escapedPattern(for: inHost ? c.lowercased() : String(c))
            } else if i == layout.queryIndex {
                regex += "\\?"
            } else if c == "*" {
                regex += (!inHost || i == hostOnlyTail) ? ".*" : "[^/?]*"
            } else if c == "?" {
                regex += inHost ? "[^/?]" : "."
            } else {
                regex += NSRegularExpression.escapedPattern(for: inHost ? c.lowercased() : String(c))
            }
            i += 1
        }
        regex += ")\\z"
        return CompiledWildcard(regex: regex, hasScheme: layout.scheme != nil, hasQuery: layout.queryIndex != nil, hasPath: layout.hasPath)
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
