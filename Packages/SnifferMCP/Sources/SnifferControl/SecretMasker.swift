import Foundation

/// Masks secrets before captured traffic goes to an AI agent (and from there to its model provider).
///
/// Pure and deterministic. A masked value keeps a hint for debugging: `•••• (masked, 182 chars)`.
/// Covers:
/// - headers `Authorization`, `Proxy-Authorization` (scheme kept), `Cookie`, `Set-Cookie` (names and
///   attributes kept), `X-Api-Key`, and any header whose name contains `token`, `secret` or `key`;
/// - query parameters and form fields with sensitive names;
/// - JSON body fields with sensitive names, at any depth (a sensitive object/array is masked whole);
/// - JWT-looking strings anywhere in text (`eyJ….….…`);
/// - `user:pass@` in URLs.
public struct SecretMasker: Sendable {
    public static let standard = SecretMasker()

    /// Normalized names (lowercase, `_`/`-`/`.` removed) that are always secret.
    public static let sensitiveNames: Set<String> = [
        "accesstoken", "refreshtoken", "idtoken", "token", "password", "passwd", "pwd", "secret",
        "clientsecret", "apikey", "key", "session", "sessionid", "sid", "jwt", "authorization",
        "auth", "otp", "codeverifier", "signature", "privatekey",
    ]
    /// Normalized name suffixes that are secret (`csrfToken`, `client_secret`, `x-api-key`, `newPassword`…).
    public static let sensitiveSuffixes = ["token", "secret", "password", "apikey", "sessionid", "privatekey"]

    public let extraSensitiveNames: Set<String>

    public init(extraSensitiveNames: Set<String> = []) {
        self.extraSensitiveNames = Set(extraSensitiveNames.map(Self.normalize))
    }

    // MARK: - Primitives

    /// `•••• (masked, N chars)`
    public static func mask(_ value: String) -> String {
        "•••• (masked, \(value.count) chars)"
    }

    public static func isMasked(_ value: String) -> Bool {
        value.contains("•••• (masked, ")
    }

    static func normalize(_ name: String) -> String {
        name.lowercased().filter { $0 != "_" && $0 != "-" && $0 != "." }
    }

    /// Whether a query/form/JSON field name is secret.
    public func isSensitiveFieldName(_ name: String) -> Bool {
        let normalized = Self.normalize(name)
        if Self.sensitiveNames.contains(normalized) || extraSensitiveNames.contains(normalized) { return true }
        return Self.sensitiveSuffixes.contains { normalized.hasSuffix($0) }
    }

    /// Whether a header's value is secret.
    public func isSensitiveHeaderName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let always: Set<String> = ["authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key"]
        if always.contains(lower) { return true }
        return lower.contains("token") || lower.contains("secret") || lower.contains("key")
            || extraSensitiveNames.contains(Self.normalize(name))
    }

    // MARK: - Headers

    public func maskHeaders(_ headers: [HTTPHeader]) -> [HTTPHeader] {
        headers.map { HTTPHeader(name: $0.name, value: maskHeaderValue(name: $0.name, value: $0.value)) }
    }

    public func maskHeaderValue(name: String, value: String) -> String {
        switch name.lowercased() {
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
        default:
            if isSensitiveHeaderName(name) { return Self.mask(value) }
            return maskJWTs(in: value)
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

    /// Masks `user:pass@`, sensitive query parameters and JWTs. The result is for reading, not for requesting.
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
        // query: between ? and #
        if let questionMark = result.firstIndex(of: "?") {
            let queryStart = result.index(after: questionMark)
            let queryEnd = result[queryStart...].firstIndex(of: "#") ?? result.endIndex
            let query = String(result[queryStart..<queryEnd])
            result.replaceSubrange(queryStart..<queryEnd, with: maskFormEncoded(query))
        }
        return maskJWTs(in: result)
    }

    /// Masks sensitive fields of `a=1&token=x` (query strings and `application/x-www-form-urlencoded` bodies).
    public func maskFormEncoded(_ string: String) -> String {
        string.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            guard let equals = pair.firstIndex(of: "=") else { return String(pair) }
            let rawName = String(pair[..<equals])
            let name = rawName.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawName
            guard isSensitiveFieldName(name) else { return String(pair) }
            return rawName + "=" + Self.mask(String(pair[pair.index(after: equals)...]))
        }.joined(separator: "&")
    }

    // MARK: - Bodies and free text

    /// Masks a text body: JSON fields if it parses as JSON, form fields if it is form-encoded, JWTs always.
    public func maskBody(_ text: String, contentType: String?) -> String {
        let type = contentType?.lowercased() ?? ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if type.contains("json") || trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let masked = maskJSON(text) { return masked }
        }
        if type.contains("x-www-form-urlencoded") {
            return maskJWTs(in: maskFormEncoded(text))
        }
        return maskJWTs(in: text)
    }

    /// Masks a body payload (text only; base64 bodies are binary and pass as is).
    public func maskBody(_ body: BodyPayload) -> BodyPayload {
        guard body.encoding == .text else { return body }
        var copy = body
        copy.data = maskBody(body.data, contentType: body.contentType)
        return copy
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
                result[key] = isSensitiveFieldName(key) ? maskEverything(child) : maskJSON(child)
            }
            return .object(result)
        case .array(let array): return .array(array.map(maskJSON))
        case .string(let string): return .string(maskJWTs(in: string))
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
                result[key] = isSensitiveFieldName(key) ? maskAllScalars(child) : maskJSONObject(child)
            }
            return result
        }
        if let array = object as? [Any] { return array.map(maskJSONObject) }
        if let string = object as? String { return maskJWTs(in: string) }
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

    private static var jwtRegex: Regex<Substring> { #/eyJ[A-Za-z0-9_\-]{2,}\.[A-Za-z0-9_\-]{2,}\.[A-Za-z0-9_\-]*/# }

    /// Replaces every JWT-looking substring.
    public func maskJWTs(in text: String) -> String {
        guard text.contains("eyJ") else { return text }
        return text.replacing(Self.jwtRegex) { match in Self.mask(String(match.output)) }
    }

    /// Masks free text such as `console.log` output and error messages.
    public func maskText(_ text: String) -> String {
        maskJWTs(in: text)
    }

    // MARK: - DTOs

    public func mask(_ summary: RequestSummary) -> RequestSummary {
        var copy = summary
        copy.url = maskURL(summary.url)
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

    /// Rules carry what the owner or agent typed; Map Local headers/body may hold real tokens.
    public func mask(_ rule: RuleDTO) -> RuleDTO {
        var copy = rule
        if var mapLocal = rule.mapLocal {
            mapLocal.headers = maskHeaders(mapLocal.headers)
            mapLocal.body = maskBody(mapLocal.body, contentType: mapLocal.headers.first { $0.name.lowercased() == "content-type" }?.value)
            copy.mapLocal = mapLocal
        }
        copy.pattern = maskJWTs(in: rule.pattern)
        return copy
    }
}
