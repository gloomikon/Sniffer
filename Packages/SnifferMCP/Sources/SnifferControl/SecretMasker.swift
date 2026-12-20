import Foundation

/// Masks secrets before captured traffic goes to an AI agent (and from there to its model provider).
///
/// Pure and deterministic. A masked value keeps a hint for debugging: `•••• (masked, 182 chars)`.
/// Covers:
/// - headers `Authorization`, `Proxy-Authorization` (scheme kept), `Cookie`, `Set-Cookie` (names and
///   attributes kept), `X-Api-Key`, and any header whose name looks secret (`token`, `secret`, `key`,
///   `session`, `csrf`, `X-Auth`…); URL-bearing headers (`Location`, `Referer`, `Content-Location`, `Link`)
///   are masked like URLs;
/// - query parameters, URL fragments (`#access_token=…`) and form fields with sensitive names;
/// - JSON body fields with sensitive names, at any depth (under a sensitive key, every string/number is masked);
/// - bodies that do not parse as JSON (cut, NDJSON, SSE, XSSI-prefixed): `"key": "value"` pairs (also escaped
///   and unterminated), `"key": 123` and `key=value`;
/// - JWT-looking strings anywhere in text (`eyJ….….…`);
/// - `user:pass@` in URLs;
/// - IP addresses (`masksIPAddresses`): fields named like `ip`, `geo_ip`, `X-Forwarded-For`, and public IPv4
///   literals anywhere in text (private, loopback and `x.x.x.0` addresses stay readable);
/// - signed-token path segments (`masksPathTokens`): long random-looking segments of URL paths, in URLs and
///   in URLs found in text (`/a6836101…:2026…:V3hL…==/1/2.mp4`).
public struct SecretMasker: Sendable {
    public static let standard = SecretMasker()

    /// Normalized names (lowercase, `_`/`-`/`.` removed) that are always secret.
    public static let sensitiveNames: Set<String> = [
        "accesstoken", "refreshtoken", "idtoken", "token", "password", "passwd", "pwd", "secret",
        "clientsecret", "apikey", "key", "session", "sessionid", "sid", "jwt", "authorization",
        "auth", "otp", "codeverifier", "signature", "sig", "privatekey", "credential", "credentials",
        "secretkey", "secretaccesskey", "accesskeyid", "cookie", "bearer", "csrf", "xsrf",
    ]
    /// Normalized name suffixes that are secret (`csrfToken`, `client_secret`, `x-api-key`, `newPassword`…).
    public static let sensitiveSuffixes = [
        "token", "secret", "password", "key", "signature", "credential", "credentials", "sessionid",
        "cookie", "bearer", "csrf", "xsrf",
    ]
    /// Substrings that make a header name secret.
    static let sensitiveHeaderFragments = ["token", "secret", "key", "session", "csrf", "xsrf", "password", "signature", "credential", "cookie"]
    /// Headers whose value is a URL (or URLs).
    static let urlHeaders: Set<String> = ["location", "content-location", "referer", "link", "refresh"]
    /// Content types whose non-UTF-8 bytes may be passed on as base64 when masking.
    static let binaryTypePrefixes = ["image/", "video/", "audio/", "font/", "application/octet-stream"]

    /// Normalized field and header names whose value is an IP address.
    public static let ipFieldNames: Set<String> = [
        "ip", "ipaddr", "ipaddress", "ipv4", "ipv6", "clientip", "remoteip", "remoteaddr", "remoteaddress",
        "userip", "geoip", "realip", "xrealip", "publicip", "lastip", "originip", "sourceip", "srcip",
        "forwardedfor", "xforwardedfor", "cfconnectingip", "trueclientip",
    ]

    public let extraSensitiveNames: Set<String>
    /// Masks IP-named fields and public IPv4 literals.
    public let masksIPAddresses: Bool
    /// Masks long random-looking segments of URL paths (signed CDN links).
    public let masksPathTokens: Bool
    /// Set for version-like fields: IP-named fields still mask, bare IPv4 literals do not.
    private var ipv4LiteralsOff = false

    public init(extraSensitiveNames: Set<String> = [], masksIPAddresses: Bool = true, masksPathTokens: Bool = true) {
        self.extraSensitiveNames = Set(extraSensitiveNames.map(Self.normalize))
        self.masksIPAddresses = masksIPAddresses
        self.masksPathTokens = masksPathTokens
    }

    // MARK: - Primitives

    /// `•••• (masked, N chars)`
    public static func mask(_ value: String) -> String {
        "•••• (masked, \(value.count) chars)"
    }

    public static func isMasked(_ value: String) -> Bool {
        value.contains("•••• (masked, ")
    }

    /// Placeholder for a body that is neither text nor a clearly binary type.
    public static func withheldBinary(size: Int) -> String {
        "binary body withheld (\(size) bytes)"
    }

    static func normalize(_ name: String) -> String {
        name.lowercased().filter { $0 != "_" && $0 != "-" && $0 != "." }
    }

    /// Whether a query/form/JSON field name is secret.
    public func isSensitiveFieldName(_ name: String) -> Bool {
        let normalized = Self.normalize(name)
        guard !normalized.isEmpty else { return false }
        if Self.sensitiveNames.contains(normalized) || extraSensitiveNames.contains(normalized) { return true }
        if masksIPAddresses, Self.ipFieldNames.contains(normalized) { return true }
        return Self.sensitiveSuffixes.contains { normalized.hasSuffix($0) }
    }

    /// Whether a header's value is secret.
    public func isSensitiveHeaderName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let always: Set<String> = ["authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key"]
        if always.contains(lower) { return true }
        if Self.sensitiveHeaderFragments.contains(where: { lower.contains($0) }) { return true }
        if isSensitiveFieldName(name) { return true }
        // X-Auth, X-CSRF, X-Sig…
        if lower.hasPrefix("x-") { return isSensitiveFieldName(String(lower.dropFirst(2))) }
        return false
    }

    /// Whether non-UTF-8 bytes of this type may be shown as base64.
    public static func isClearlyBinary(contentType: String?) -> Bool {
        guard let type = contentType?.lowercased().trimmingCharacters(in: .whitespaces) else { return false }
        return binaryTypePrefixes.contains { type.hasPrefix($0) }
    }

    // MARK: - Headers

    public func maskHeaders(_ headers: [HTTPHeader]) -> [HTTPHeader] {
        headers.map { HTTPHeader(name: $0.name, value: maskHeaderValue(name: $0.name, value: $0.value)) }
    }

    public func maskHeaderValue(name: String, value: String) -> String {
        let lower = name.lowercased()
        switch lower {
        case "authorization", "proxy-authorization":
            // Keep the scheme: «Bearer •••• (masked, 180 chars)».
            if let space = value.firstIndex(of: " ") {
                let scheme = value[..<space]
                let credentials = value[value.index(after: space)...].trimmingCharacters(in: .whitespaces)
                if !scheme.isEmpty, scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), !credentials.isEmpty {
                    return "\(scheme) \(Self.mask(credentials))"
                }
            }
            return Self.mask(value)
        case "cookie":
            return value.split(separator: ";", omittingEmptySubsequences: false)
                .map { maskCookiePair(String($0)) }
                .joined(separator: ";")
        case "set-cookie":
            // Only the first pair is the cookie; the rest are attributes (Path, Expires, HttpOnly…).
            var parts = value.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            if !parts.isEmpty { parts[0] = maskCookiePair(parts[0]) }
            return parts.joined(separator: ";")
        case "link":
            // <https://…?token=x>; rel="next"
            return Self.replace(Self.angleURLRegex, in: value) { groups in
                "<" + maskURL(groups[1] ?? "") + ">"
            }
        default:
            if isSensitiveHeaderName(name) { return Self.mask(value) }
            if Self.urlHeaders.contains(lower) { return maskURL(value) }
            let literals = Self.isVersionLikeName(name) ? withoutIPv4Literals : self
            return literals.maskLiterals(in: maskJWTs(in: value))
        }
    }

    private func maskCookiePair(_ pair: String) -> String {
        guard let equals = pair.firstIndex(of: "=") else {
            return pair.trimmingCharacters(in: .whitespaces).isEmpty ? pair : Self.mask(pair)
        }
        let name = pair[...equals]
        let value = String(pair[pair.index(after: equals)...])
        return name + Self.mask(value)
    }

    // MARK: - URLs

    /// Masks `user:pass@`, sensitive query and fragment parameters and JWTs. The result is for reading,
    /// not for requesting.
    public func maskURL(_ url: String) -> String {
        var result = url
        // userinfo: scheme://user:pass@host
        if let schemeEnd = result.range(of: "://") {
            let authorityStart = schemeEnd.upperBound
            let authorityEnd = result[authorityStart...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? result.endIndex
            if let at = result[authorityStart..<authorityEnd].lastIndex(of: "@") {
                let userInfo = String(result[authorityStart..<at])
                result.replaceSubrange(authorityStart..<at, with: Self.mask(userInfo))
            }
        }
        // fragment first (it is after the query), e.g. OAuth implicit flow `#access_token=…`
        if let hash = result.firstIndex(of: "#") {
            let fragmentStart = result.index(after: hash)
            let fragment = String(result[fragmentStart...])
            if fragment.contains("=") {
                result.replaceSubrange(fragmentStart..., with: maskFormEncoded(fragment))
            }
        }
        // query: between ? and #
        if let questionMark = result.firstIndex(of: "?") {
            let queryStart = result.index(after: questionMark)
            let queryEnd = result[queryStart...].firstIndex(of: "#") ?? result.endIndex
            let query = String(result[queryStart..<queryEnd])
            result.replaceSubrange(queryStart..<queryEnd, with: maskFormEncoded(query))
        }
        if masksPathTokens { result = maskPathTokens(inURL: result) }
        if masksIPAddresses { result = maskIPv4(in: result) }
        return maskJWTs(in: result)
    }

    /// Masks sensitive fields of `a=1&token=x` (query strings, fragments, form-encoded bodies).
    public func maskFormEncoded(_ string: String) -> String {
        string.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            guard let equals = pair.firstIndex(of: "=") else { return String(pair) }
            let rawName = String(pair[..<equals])
            let name = rawName.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawName
            let value = String(pair[pair.index(after: equals)...])
            guard isSensitiveFieldName(name), !Self.isMasked(value) else { return String(pair) }
            return rawName + "=" + Self.mask(value)
        }.joined(separator: "&")
    }

    // MARK: - Bodies and free text

    /// Masks a text body: structurally if it parses as JSON (also after an XSSI prefix such as `)]}'`),
    /// field-wise if it is form-encoded, otherwise with the loose patterns (`"key": "…"`, `key=value`, JWTs).
    public func maskBody(_ text: String, contentType: String?) -> String {
        let type = contentType?.lowercased() ?? ""
        if let masked = maskJSONDocument(text, looksLikeJSON: type.contains("json")) { return masked }
        if type.contains("x-www-form-urlencoded") {
            return maskJWTs(in: maskFormEncoded(text))
        }
        return maskLoose(text)
    }

    /// Masks a body payload. Text is masked in place (prefer masking before cutting:
    /// `BodyPayload(body:contentType:maxBytes:masker:)`). Base64 passes only for clearly binary types;
    /// anything else is withheld.
    public func maskBody(_ body: BodyPayload) -> BodyPayload {
        switch body.encoding {
        case .text:
            var copy = body
            copy.data = maskBody(body.data, contentType: body.contentType)
            return copy
        case .base64:
            if Self.isClearlyBinary(contentType: body.contentType) { return body }
            return BodyPayload(contentType: body.contentType, size: body.size, encoding: .text,
                               data: Self.withheldBinary(size: body.size), truncated: false)
        }
    }

    private static let xssiPrefixes = [")]}'", "while(1);", "for(;;);"]

    private func maskJSONDocument(_ text: String, looksLikeJSON: Bool) -> String? {
        let trimmed = text.drop { $0.isWhitespace }
        if let prefix = Self.xssiPrefixes.first(where: { trimmed.hasPrefix($0) }) {
            let afterPrefix = trimmed.dropFirst(prefix.count)
            guard let bodyStart = afterPrefix.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return nil }
            guard let masked = maskJSON(String(afterPrefix[bodyStart...])) else { return nil }
            return String(text[..<bodyStart]) + masked
        }
        guard looksLikeJSON || trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return nil }
        return maskJSON(text)
    }

    /// Masks JSON text; nil if it is not JSON. Keys come out sorted.
    public func maskJSON(_ text: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else { return nil }
        let masked = maskJSONObject(object)
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        if text.contains("\n") { options.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(withJSONObject: masked, options: options) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Masks a decoded `JSONValue` the same way.
    public func maskJSON(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object):
            var result: [String: JSONValue] = [:]
            for (key, child) in object {
                let inner = Self.isVersionLikeName(key) ? withoutIPv4Literals : self
                result[key] = isSensitiveFieldName(key) ? maskEverything(child) : inner.maskJSON(child)
            }
            return .object(result)
        case .array(let array): return .array(array.map(maskJSON))
        case .string(let string): return .string(maskLoose(string))
        default: return value
        }
    }

    private func maskEverything(_ value: JSONValue) -> JSONValue {
        switch value {
        case .null, .bool: value
        case .int(let number): .string(Self.mask(String(number)))
        case .double(let number): .string(Self.mask(String(number)))
        case .string(let string): .string(Self.mask(string))
        case .array(let array): .array(array.map(maskEverything))
        case .object(let object): .object(object.mapValues(maskEverything))
        }
    }

    private func maskJSONObject(_ object: Any) -> Any {
        if let dictionary = object as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, child) in dictionary {
                let inner = Self.isVersionLikeName(key) ? withoutIPv4Literals : self
                result[key] = isSensitiveFieldName(key) ? maskAllScalars(child) : inner.maskJSONObject(child)
            }
            return result
        }
        if let array = object as? [Any] { return array.map(maskJSONObject) }
        // Strings may embed JSON, URLs with tokens or JWTs.
        if let string = object as? String { return maskLoose(string) }
        return object
    }

    /// Under a sensitive key: every string/number at any depth is masked (booleans and nulls stay).
    private func maskAllScalars(_ object: Any) -> Any {
        if let dictionary = object as? [String: Any] { return dictionary.mapValues(maskAllScalars) }
        if let array = object as? [Any] { return array.map(maskAllScalars) }
        if let string = object as? String { return Self.mask(string) }
        if let number = object as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number }
            return Self.mask(number.stringValue)
        }
        return object
    }

    /// Pattern-based masking for text that is not (complete) JSON: `"key": "value"` (plain, escaped,
    /// or unterminated at the end), `"key": 123`, `key=value`, and JWTs.
    public func maskLoose(_ text: String) -> String {
        var result = text
        if result.contains(":") {
            result = maskValueGroup(Self.jsonStringPairRegex, in: result)
            if result.contains("\\\"") { result = maskValueGroup(Self.escapedJSONStringPairRegex, in: result) }
            result = maskValueGroup(Self.jsonNumberPairRegex, in: result)
        }
        if result.contains("=") { result = maskValueGroup(Self.assignmentRegex, in: result) }
        return maskLiterals(in: maskJWTs(in: result))
    }

    /// Value-based passes that do not depend on a field name: path tokens in URLs, then public IPv4.
    func maskLiterals(in text: String) -> String {
        var result = text
        if masksPathTokens, result.contains(":/") || result.contains(":\\/") {
            result = Self.replace(Self.textURLRegex, in: result) { groups in
                // Sentence punctuation after a URL is not part of it.
                let whole = groups[0] ?? ""
                let trailing = whole.reversed().prefix { ".,;:!?".contains($0) }.count
                return maskPathTokens(inURL: String(whole.dropLast(trailing))) + String(whole.suffix(trailing))
            }
        }
        if masksIPAddresses, !ipv4LiteralsOff { result = maskIPv4(in: result) }
        return result
    }

    // MARK: - IP addresses

    /// Masks public IPv4 literals. Private, loopback, link-local, CGNAT, multicast and `x.x.x.0`
    /// (network addresses and version strings such as `Chrome/158.0.0.0`) stay readable.
    public func maskIPv4(in text: String) -> String {
        guard text.contains(".") else { return text }
        return Self.replace(Self.ipv4Regex, in: text) { groups in
            let whole = groups[0] ?? ""
            let octets = groups[1...4].compactMap { $0.flatMap { Int($0) } }
            guard octets.count == 4, Self.isPublicIPv4(octets) else { return whole }
            return Self.mask(whole)
        }
    }

    /// A host as the agent may see it: a public IPv4 host is masked.
    public func maskHost(_ host: String) -> String {
        masksIPAddresses ? maskIPv4(in: host) : host
    }

    /// Fields whose value is a version, not an address (`version`, `appVersion`, `build`, `User-Agent`).
    static func isVersionLikeName(_ name: String) -> Bool {
        let normalized = normalize(name)
        return ["version", "build", "agent"].contains { normalized.contains($0) }
    }

    /// The same masker without the IPv4 pass, for version-like fields.
    var withoutIPv4Literals: SecretMasker {
        guard masksIPAddresses else { return self }
        var copy = self
        copy.ipv4LiteralsOff = true
        return copy
    }

    static func isPublicIPv4(_ o: [Int]) -> Bool {
        guard o.count == 4, o.allSatisfy({ (0...255).contains($0) }) else { return false }
        let (a, b, d) = (o[0], o[1], o[3])
        if a == 0 || a == 10 || a == 127 || a >= 224 || d == 0 { return false }
        if a == 169 && b == 254 { return false }
        if a == 172 && (16...31).contains(b) { return false }
        if a == 192 && b == 168 { return false }
        if a == 100 && (64...127).contains(b) { return false }
        return true
    }

    // MARK: - Path tokens

    /// Masks token-like segments of a URL's path; the scheme, host, query and fragment stay as they are.
    /// Also handles JSON-escaped URLs (`https:\/\/host\/seg`).
    public func maskPathTokens(inURL url: String) -> String {
        // The earliest separator: a later plain `://` may sit in the query of an escaped URL.
        let separators = [url.range(of: "://"), url.range(of: ":\\/\\/")].compactMap { $0 }
        guard let separator = separators.min(by: { $0.lowerBound < $1.lowerBound }) else { return url }
        let afterScheme = separator.upperBound
        guard let pathStart = url[afterScheme...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }),
              url[pathStart] == "/" else { return url }
        let pathEnd = url[pathStart...].firstIndex(where: { $0 == "?" || $0 == "#" }) ?? url.endIndex
        let segments = url[pathStart..<pathEnd].split(separator: "/", omittingEmptySubsequences: false).map { segment -> String in
            // In a JSON-escaped URL a segment ends with the backslash of the next `\/`.
            let escaped = segment.hasSuffix("\\")
            let core = escaped ? String(segment.dropLast()) : String(segment)
            guard Self.isTokenSegment(core) else { return String(segment) }
            return Self.mask(core) + (escaped ? "\\" : "")
        }
        var result = url
        result.replaceSubrange(pathStart..<pathEnd, with: segments.joined(separator: "/"))
        return result
    }

    private static let tokenSegmentCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_~.+=:%,")

    /// A path segment that looks like a signature or token rather than a name: 32+ characters, URL-safe,
    /// not a UUID or pure hex, with a run of 24+ letters and digits that mixes at least 3 of each.
    static func isTokenSegment(_ segment: String) -> Bool {
        guard segment.count >= 32, segment.allSatisfy(tokenSegmentCharacters.contains) else { return false }
        if segment.count == 36, UUID(uuidString: segment) != nil { return false }
        // Pure hex is usually an id, a commit or a content hash; signed links carry non-hex characters.
        if segment.allSatisfy(\.isHexDigit) { return false }
        var run = (length: 0, letters: 0, digits: 0)
        for character in segment {
            if character.isASCII && character.isLetter {
                run.length += 1; run.letters += 1
            } else if character.isASCII && character.isNumber {
                run.length += 1; run.digits += 1
            } else {
                run = (0, 0, 0)
                continue
            }
            if run.length >= 24 && run.letters >= 3 && run.digits >= 3 { return true }
        }
        return false
    }

    /// Replaces every JWT-looking substring.
    public func maskJWTs(in text: String) -> String {
        guard text.contains("eyJ") else { return text }
        return Self.replace(Self.jwtRegex, in: text) { groups in Self.mask(groups[0] ?? "") }
    }

    /// Masks free text such as `console.log` output and error messages.
    public func maskText(_ text: String) -> String {
        maskLoose(text)
    }

    /// Masks JavaScript rule source: the loose patterns, plus string literals longer than 20 characters
    /// on lines that mention auth/token/key/secret/password/cookie.
    public func maskScriptSource(_ source: String) -> String {
        maskLoose(source).components(separatedBy: "\n").map { line in
            let lower = line.lowercased()
            guard Self.scriptSecretHints.contains(where: { lower.contains($0) }) else { return line }
            return Self.replace(Self.longStringLiteralRegex, in: line) { groups in
                let quote = groups[1] ?? "\""
                let content = groups[2] ?? ""
                if Self.isMasked(content) { return quote + content + quote }
                return quote + Self.mask(content) + quote
            }
        }.joined(separator: "\n")
    }

    private static let scriptSecretHints = ["auth", "token", "key", "secret", "password", "cookie"]

    // MARK: - Regex plumbing

    // NSRegularExpression is Sendable (immutable, thread-safe).
    private static let jwtRegex = regex(#"eyJ[A-Za-z0-9_\-]{2,}\.[A-Za-z0-9_\-]{2,}\.[A-Za-z0-9_\-]*"#)
    /// "name" : "value" — the value may be unterminated at the end of the text.
    private static let jsonStringPairRegex = regex(#""([^"\\\r\n]{1,128})"\s*:\s*"((?:[^"\\]|\\.)*)(?:"|\z)"#)
    /// \"name\" : \"value\" — JSON embedded in a JSON string.
    private static let escapedJSONStringPairRegex = regex(#"\\"([^"\\\r\n]{1,128})\\"\s*:\s*\\"((?:[^"\\]|\\[^"])*)(?:\\"|\z)"#)
    /// "name" : 123
    private static let jsonNumberPairRegex = regex(#""([^"\\\r\n]{1,128})"\s*:\s*(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)"#)
    /// name=value
    private static let assignmentRegex = regex(#"(?<![A-Za-z0-9_.\-])([A-Za-z0-9_.\-]{1,128})=([^&\s;,"'<>]+)"#)
    /// An IPv4 literal not glued to other digits, dots or word characters, and not a `Name/1.2.3.4` version.
    private static let ipv4Regex = regex(#"(?<![\w.])(?<!\w/)(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?!\d|\.\d)"#)
    /// An absolute http(s) URL in text, also JSON-escaped (`https:\/\/…`).
    private static let textURLRegex = regex(#"https?:(?:\\?/){2}[^\s"'<>()\[\]{}`^|]+"#)
    /// <url>
    private static let angleURLRegex = regex(#"<([^>]*)>"#)
    /// A JS string literal with more than 20 characters of content.
    private static let longStringLiteralRegex = regex(#"(["'`])((?:(?!\1)[^\\\n]|\\.){21,})\1"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // Patterns are constants; a failure here is a programming error caught by the tests.
        try! NSRegularExpression(pattern: pattern)
    }

    /// Masks group 2 (the value) wherever group 1 (the name) is a sensitive field name.
    private func maskValueGroup(_ regex: NSRegularExpression, in text: String) -> String {
        Self.replace(regex, in: text) { groups in
            let whole = groups[0] ?? ""
            guard let name = groups[1], let value = groups[2], isSensitiveFieldName(name),
                  !value.isEmpty, !Self.isMasked(value) else { return whole }
            // Replace only the value inside the match.
            guard let range = whole.range(of: value, options: .backwards) else { return whole }
            return whole.replacingCharacters(in: range, with: Self.mask(value))
        }
    }

    /// Replaces each match with `transform(groups)`, where `groups[0]` is the whole match.
    private static func replace(_ regex: NSRegularExpression, in text: String, _ transform: ([String?]) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let groups: [String?] = (0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : ns.substring(with: range)
            }
            result += transform(groups)
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    // MARK: - DTOs

    public func mask(_ summary: RequestSummary) -> RequestSummary {
        var copy = summary
        copy.url = maskURL(summary.url)
        copy.host = maskHost(summary.host)
        return copy
    }

    public func mask(_ detail: RequestDetail) -> RequestDetail {
        var copy = detail
        copy.summary = mask(detail.summary)
        copy.requestHeaders = maskHeaders(detail.requestHeaders)
        copy.responseHeaders = detail.responseHeaders.map(maskHeaders)
        copy.requestBody = detail.requestBody.map(maskBody)
        copy.responseBody = detail.responseBody.map(maskBody)
        copy.error = detail.error.map(maskText)
        return copy
    }

    public func mask(_ result: TestScriptResult) -> TestScriptResult {
        var copy = result
        copy.headers = result.headers.map(maskHeaders)
        copy.body = result.body.map(maskBody)
        copy.logs = result.logs.map(maskText)
        copy.error = result.error.map(maskText)
        return copy
    }

    /// Rules carry what the owner or agent typed; Map Local headers/body and script source may hold real tokens.
    public func mask(_ rule: RuleDTO) -> RuleDTO {
        var copy = rule
        if var mapLocal = rule.mapLocal {
            let contentType = mapLocal.headers.first { $0.name.lowercased() == "content-type" }?.value
            mapLocal.headers = maskHeaders(mapLocal.headers)
            mapLocal.body = maskBody(mapLocal.body, contentType: contentType)
            copy.mapLocal = mapLocal
        }
        if let script = rule.script {
            copy.script = ScriptPayload(source: maskScriptSource(script.source))
        }
        if var mapRemote = rule.mapRemote {
            mapRemote.destination = maskURL(mapRemote.destination)
            copy.mapRemote = mapRemote
        }
        copy.pattern = maskURL(rule.pattern)
        return copy
    }
}

extension BodyPayload {
    /// Bodies up to this size are masked whole (so JSON still parses) before being cut.
    public static let maskWholeBodyLimit = 8 * 1024 * 1024

    /// Builds a payload for the agent. With a `masker`, the body is masked first and cut afterwards,
    /// so a cut never hides a secret from the JSON-aware masking; non-text bytes pass as base64 only for
    /// clearly binary types (image/*, video/*, audio/*, font/*, application/octet-stream) and are
    /// withheld otherwise. Without a masker it behaves like `init(body:contentType:maxBytes:)`.
    public init(body: Data, contentType: String?, maxBytes: Int, masker: SecretMasker?) {
        guard let masker else {
            self.init(body: body, contentType: contentType, maxBytes: maxBytes)
            return
        }
        let limit = max(0, maxBytes)
        let wholeBody = body.count <= Self.maskWholeBodyLimit
        // Huge bodies would not parse as JSON once cut anyway: mask a prefix with the loose patterns.
        let source = wholeBody ? body : body.prefix(limit)
        let text: String? = wholeBody ? String(validating: source, as: UTF8.self) : Self.decodeUTF8Prefix(source)
        if let text {
            let masked = masker.maskBody(text, contentType: contentType)
            let (cut, wasCut) = Self.utf8Prefix(masked, maxBytes: limit)
            self.init(contentType: contentType, size: body.count, encoding: .text, data: cut, truncated: wasCut || !wholeBody)
        } else if SecretMasker.isClearlyBinary(contentType: contentType) {
            let slice = body.prefix(limit)
            self.init(contentType: contentType, size: body.count, encoding: .base64,
                      data: slice.base64EncodedString(), truncated: slice.count < body.count)
        } else {
            self.init(contentType: contentType, size: body.count, encoding: .text,
                      data: SecretMasker.withheldBinary(size: body.count), truncated: false)
        }
    }

    /// Valid UTF-8 for `data`, allowing the last character to be cut (drops up to 3 trailing bytes).
    static func decodeUTF8Prefix(_ data: Data) -> String? {
        var slice = data[...]
        for _ in 0...3 {
            if let text = String(validating: slice, as: UTF8.self) { return text }
            guard !slice.isEmpty else { return nil }
            slice = slice.dropLast()
        }
        return nil
    }

    /// The longest prefix of `text` that fits in `maxBytes` of UTF-8 without splitting a character.
    static func utf8Prefix(_ text: String, maxBytes: Int) -> (String, Bool) {
        guard text.utf8.count > maxBytes else { return (text, false) }
        return (decodeUTF8Prefix(Data(text.utf8.prefix(maxBytes))) ?? "", true)
    }
}
