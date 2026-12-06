import Foundation
import SnifferCore

/// Display strings for captured exchanges.
nonisolated enum ExchangeFormatting {
    /// Longer bodies are cut for display; SwiftUI text gets slow past this.
    static let displayLimit = 256 * 1024

    static func status(_ exchange: Exchange) -> String {
        switch exchange.state {
        case .active: return exchange.kind == .tunnel ? "Tunnel" : "…"
        case .failed: return exchange.statusCode.map(String.init) ?? "Failed"
        case .completed:
            if exchange.kind == .tunnel { return "Tunnel" }
            return exchange.statusCode.map(String.init) ?? "—"
        }
    }

    static func duration(_ exchange: Exchange) -> String {
        guard let duration = exchange.duration else { return "" }
        if duration < 1 { return "\(Int((duration * 1000).rounded())) ms" }
        return String(format: "%.1f s", duration)
    }

    static func size(_ exchange: Exchange) -> String {
        let bytes = exchange.kind == .tunnel ? exchange.bytesDown : exchange.responseBody.totalSize
        guard exchange.state != .active || bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func headers(_ headers: [Header]) -> String {
        headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
    }

    /// Pretty JSON when the body parses as JSON, UTF-8 text when it decodes, otherwise a size note.
    static func body(_ body: Body) -> String {
        guard body.totalSize > 0 else { return "" }
        var text: String
        if let json = try? JSONSerialization.jsonObject(with: body.data, options: [.fragmentsAllowed]),
           JSONSerialization.isValidJSONObject(json) || json is String || json is NSNumber,
           let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .withoutEscapingSlashes, .fragmentsAllowed]) {
            text = String(decoding: pretty, as: UTF8.self)
        } else if let utf8 = String(data: body.data, encoding: .utf8) {
            text = utf8
        } else {
            return "Binary body, \(ByteCountFormatter.string(fromByteCount: Int64(body.totalSize), countStyle: .file))"
        }
        if text.utf8.count > displayLimit {
            text = String(decoding: Array(text.utf8.prefix(displayLimit)), as: UTF8.self)
            text += "\n\n[Showing the first \(displayLimit / 1024) KB]"
        }
        if body.isTruncated {
            text += "\n\n[Captured \(body.data.count) of \(body.totalSize) bytes]"
        }
        return text
    }

    // MARK: URL parts

    static func path(_ exchange: Exchange) -> String {
        if exchange.kind == .tunnel { return exchange.port == 443 ? "" : ":\(exchange.port)" }
        guard let components = URLComponents(string: exchange.url) else { return exchange.url }
        var path = components.percentEncodedPath
        if path.isEmpty { path = "/" }
        if let query = components.percentEncodedQuery { path += "?" + query }
        return path
    }

    static func queryItems(_ exchange: Exchange) -> [URLQueryItem] {
        URLComponents(string: exchange.url)?.queryItems ?? []
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    /// Wall-clock start time, e.g. "10:42:07.120". Main-actor callers only (the formatter isn't thread-safe).
    static func clock(_ exchange: Exchange) -> String {
        clockFormatter.string(from: exchange.startedAt)
    }

    // MARK: Headers

    static func header(_ name: String, in headers: [Header]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    static func responseContentType(_ exchange: Exchange) -> String {
        header("Content-Type", in: exchange.responseHeaders)?.lowercased() ?? ""
    }

    // MARK: Copy

    /// A runnable `curl` command for the request. Bodies that aren't UTF-8 are left out with a note.
    static func curl(_ exchange: Exchange) -> String {
        var parts = ["curl"]
        if exchange.method != "GET" || exchange.requestBody.totalSize > 0 {
            parts.append("-X \(shellQuote(exchange.method))")
        }
        parts.append(shellQuote(exchange.url))
        let skipped: Set<String> = ["content-length", "connection", "proxy-connection", "keep-alive", "transfer-encoding", "host"]
        for header in exchange.requestHeaders where !skipped.contains(header.name.lowercased()) {
            parts.append("-H \(shellQuote("\(header.name): \(header.value)"))")
        }
        if header("Accept-Encoding", in: exchange.requestHeaders) != nil {
            parts.append("--compressed")
        }
        if exchange.requestBody.totalSize > 0 {
            if let text = String(data: exchange.requestBody.data, encoding: .utf8) {
                parts.append("--data-raw \(shellQuote(text))")
            } else {
                parts.append("# binary request body (\(exchange.requestBody.totalSize) bytes) not included")
            }
        }
        return parts.joined(separator: " \\\n  ")
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The request as an HTTP/1.1 message: request line, headers, blank line.
    static func rawRequestHead(_ exchange: Exchange) -> String {
        var lines = ["\(exchange.method) \(path(exchange)) HTTP/1.1"]
        lines += exchange.requestHeaders.map { "\($0.name): \($0.value)" }
        return lines.joined(separator: "\n")
    }

    static func rawResponseHead(_ exchange: Exchange) -> String {
        guard let code = exchange.statusCode else { return "" }
        let reason = HTTPURLResponse.localizedString(forStatusCode: code).capitalized
        var lines = ["HTTP/1.1 \(code) \(reason)"]
        lines += exchange.responseHeaders.map { "\($0.name): \($0.value)" }
        return lines.joined(separator: "\n")
    }
}
