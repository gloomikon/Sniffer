import Foundation
import SnifferCore
import SnifferRules

/// Rules prefilled from a captured exchange ("Map Local from this response…", "Script from this request…").
enum RuleDrafts {
    /// `host[:port]/path` as a wildcard pattern: no scheme (matches http and https), no query (matches any).
    static func pattern(for exchange: Exchange) -> String {
        var path = URLComponents(string: exchange.url)?.percentEncodedPath ?? "/"
        if path.isEmpty { path = "/" }
        let isDefaultPort = exchange.port == 80 || exchange.port == 443
        let authority = isDefaultPort ? exchange.host : "\(exchange.host):\(exchange.port)"
        return escapeWildcard(authority + path)
    }

    static func escapeWildcard(_ text: String) -> String {
        var out = ""
        for character in text {
            if character == "*" || character == "?" || character == "\\" { out.append("\\") }
            out.append(character)
        }
        return out
    }

    static func name(for exchange: Exchange) -> String {
        let path = URLComponents(string: exchange.url)?.path ?? ""
        return "\(exchange.method) \(path.isEmpty ? exchange.host : path)"
    }

    /// Response headers that describe a stored, decoded body (no transfer framing or compression).
    private static let droppedHeaders: Set<String> = [
        "content-length", "content-encoding", "transfer-encoding", "connection", "keep-alive", "date", "set-cookie",
    ]

    static func mapLocal(from exchange: Exchange) -> (Rule, String?) {
        let headers = exchange.responseHeaders
            .filter { !droppedHeaders.contains($0.name.lowercased()) }
            .map { RuleHeader(name: $0.name, value: $0.value) }
        let rule = Rule(
            name: name(for: exchange),
            kind: .mapLocal,
            method: exchange.method,
            pattern: pattern(for: exchange),
            mapLocal: MapLocalConfig(status: min(max(exchange.statusCode ?? 200, 200), 599), headers: headers)
        )
        return (rule, decodedText(exchange.responseBody, headers: exchange.responseHeaders) ?? "")
    }

    /// A new rule of `kind` with example values, for "New Rule" buttons.
    static func blank(_ kind: RuleKind) -> (Rule, String?) {
        var rule = Rule(name: "New \(kind.title)", kind: kind, pattern: "api.example.com/v1/*")
        var content: String?
        switch kind {
        case .mapLocal:
            rule.mapLocal = MapLocalConfig(status: 200, headers: [RuleHeader(name: "Content-Type", value: "application/json")])
            content = "{\n  \"ok\": true\n}\n"
        case .mapRemote:
            rule.pattern = "api.example.com/*"
            rule.mapRemote = MapRemoteConfig(destination: "http://localhost:3000")
        case .block:
            rule.pattern = "ads.example.com/*"
            rule.block = BlockConfig()
        case .script:
            content = scriptTemplate
        }
        return (rule, content)
    }

    static func script(from exchange: Exchange) -> (Rule, String) {
        let rule = Rule(
            name: name(for: exchange),
            kind: .script,
            method: exchange.method,
            pattern: pattern(for: exchange)
        )
        return (rule, scriptTemplate)
    }

    /// The body as text after undoing Content-Encoding; JSON is re-indented for editing.
    static func decodedText(_ body: SnifferCore.Body, headers: [Header]) -> String? {
        guard body.totalSize > 0 else { return nil }
        var data = body.data
        if let encoding = ExchangeFormatting.header("Content-Encoding", in: headers)?.lowercased(),
           let decoded = BodyFormatter.decompress(data, encoding: encoding) {
            data = decoded
        }
        if (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil {
            return BodyFormatter.prettyJSON(data)
        }
        return String(data: data, encoding: .utf8)
    }

    static let scriptTemplate = """
    // Sniffer script rule. Full API: Help ▸ Scripting Help (SCRIPTING.md).

    // Runs before the request is sent. Change req in place and return nothing to forward it,
    // or return { status, headers, json | body } to answer without contacting the server.
    function onRequest(req, ctx) {
      // if (!ctx.state.seen) {
      //   ctx.state.seen = true;
      //   return { status: 401, json: { error: "2fa_required", token: jwt.sign({ sub: "1" }) } };
      // }
    }

    // Runs on the real response. Change res in place, or return a new response object.
    function onResponse(req, res, ctx) {
      // const body = res.json();
      // if (body) { body.plan = "premium"; res.setJSON(body); }
      // console.log("status", res.status);
    }

    """
}
