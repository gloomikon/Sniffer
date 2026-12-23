import Foundation
import SnifferCore
import SnifferRules

/// Captured exchanges as rules see them.
nonisolated extension RulesInterceptor {
    static func ruleRequest(_ exchange: Exchange) -> RuleRequest {
        let (headers, body) = decoded(exchange.requestHeaders, exchange.requestBody.data)
        return RuleRequest(
            method: exchange.method,
            url: exchange.url,
            headers: headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: body
        )
    }

    /// Captured bodies are stored as sent on the wire (often gzip/br). Rules and agents get them decompressed,
    /// with Content-Encoding and Content-Length dropped so the pair stays consistent.
    static func decoded(_ headers: [Header], _ body: Data) -> ([Header], Data) {
        guard let encoding = headers.first(where: { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame })?.value,
              !body.isEmpty,
              let plain = BodyFormatter.decompress(body, encoding: encoding.lowercased()) else { return (headers, body) }
        let kept = headers.filter {
            $0.name.caseInsensitiveCompare("Content-Encoding") != .orderedSame
                && $0.name.caseInsensitiveCompare("Content-Length") != .orderedSame
        }
        return (kept, plain)
    }

    static func ruleResponse(_ exchange: Exchange) -> RuleResponse? {
        guard let status = exchange.statusCode else { return nil }
        let (headers, body) = decoded(exchange.responseHeaders, exchange.responseBody.data)
        return RuleResponse(
            status: status,
            headers: headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: body
        )
    }
}
