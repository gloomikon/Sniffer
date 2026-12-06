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
}
