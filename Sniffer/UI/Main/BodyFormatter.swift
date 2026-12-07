import Compression
import Foundation
import ImageIO
import SnifferCore

/// A body ready to show. Built off the main actor.
nonisolated enum BodyPresentation: Sendable {
    case empty
    case json(text: String, data: Data, notes: [String])
    case text(String, notes: [String])
    case image(Data, description: String, notes: [String])
    case binary(hex: String, notes: [String])
    /// multipart/form-data (or another multipart type): each part with its own preview.
    case multipart([MultipartPart], notes: [String])

    var notes: [String] {
        switch self {
        case .empty: []
        case .json(_, _, let notes), .text(_, let notes), .image(_, _, let notes), .binary(_, let notes),
             .multipart(_, let notes): notes
        }
    }

    /// Text for the Raw tab and for copying.
    var plainText: String? {
        switch self {
        case .json(let text, _, _), .text(let text, _): text
        default: nil
        }
    }
}

/// One part of a multipart body.
nonisolated struct MultipartPart: Identifiable, Sendable {
    enum Content: Sendable {
        case text(String)
        /// Pretty text and its colored form, built off the main actor.
        case json(String, AttributedString)
        case image(Data, description: String)
        case binary
    }

    let id: Int
    /// The form field name (`Content-Disposition: form-data; name="…"`).
    let name: String?
    let filename: String?
    let contentType: String?
    let size: Int
    let content: Content
    /// The part's own header block, as sent.
    var headerText: String = ""
    /// True when the preview shows only the start of the part.
    var isCut = false
}

/// One row of the JSON tree.
nonisolated struct JSONNode: Identifiable, Sendable {
    let id: Int
    let key: String
    let value: String
    let isContainer: Bool
    let children: [JSONNode]?
}

nonisolated enum BodyFormatter {
    /// Text past this is cut: NSTextView copes, but layout of tens of MB still stalls.
    static let textLimit = 2 * 1024 * 1024
    static let hexLimit = 64 * 1024
    static let treeNodeLimit = 5_000
    static let decompressLimit = 32 * 1024 * 1024

    static func present(_ body: Body, headers: [Header]) -> BodyPresentation {
        guard body.totalSize > 0 else { return .empty }
        var notes: [String] = []
        if body.isTruncated {
            notes.append("Captured \(format(body.data.count)) of \(format(body.totalSize)).")
        }
        var data = body.data
        if let encoding = ExchangeFormatting.header("Content-Encoding", in: headers)?.lowercased().trimmingCharacters(in: .whitespaces),
           !encoding.isEmpty, encoding != "identity" {
            if let decoded = decompress(data, encoding: encoding) {
                data = decoded
                notes.append("Decoded from \(encoding), \(format(body.data.count)) on the wire.")
            } else {
                notes.append("Can't decode “\(encoding)” content; showing the raw bytes.")
            }
        }
        let contentType = ExchangeFormatting.header("Content-Type", in: headers)?.lowercased() ?? ""

        if contentType.hasPrefix("multipart/"),
           let rawType = ExchangeFormatting.header("Content-Type", in: headers),
           let boundary = multipartBoundary(rawType),
           let parts = multipartParts(data, boundary: boundary), !parts.isEmpty {
            if body.isTruncated { notes.append("Parts past the captured bytes are missing.") }
            if parts.count >= multipartPartLimit { notes.append("Showing the first \(multipartPartLimit) parts.") }
            return .multipart(parts, notes: notes)
        }
        if contentType.hasPrefix("image/") || looksLikeImage(data),
           let description = imageDescription(data) {
            return .image(data, description: description, notes: notes)
        }
        if (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil {
            let pretty = prettyJSON(data, limit: textLimit)
            if pretty.utf8.count >= textLimit {
                notes.append("Showing the first \(format(textLimit)).")
            }
            return .json(text: pretty, data: data, notes: notes)
        }
        if let text = String(data: data, encoding: .utf8) ?? (contentType.contains("text") ? String(data: data, encoding: .isoLatin1) : nil) {
            return .text(limited(text, notes: &notes), notes: notes)
        }
        if data.count > hexLimit {
            notes.append("Hex shows the first \(format(hexLimit)) of \(format(data.count)).")
        }
        return .binary(hex: hexDump(data.prefix(hexLimit)), notes: notes)
    }

    static func format(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private static func limited(_ text: String, notes: inout [String]) -> String {
        guard text.utf8.count > textLimit else { return text }
        notes.append("Showing the first \(format(textLimit)).")
        return String(decoding: text.utf8.prefix(textLimit), as: UTF8.self)
    }

    // MARK: JSON

    /// Re-indents JSON text without reordering keys (JSONSerialization would sort or shuffle them).
    static func prettyJSON(_ data: Data, limit: Int = .max) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(data.count + data.count / 2)
        var indent = 0
        var inString = false
        var escaped = false
        let bytes = [UInt8](data)
        var index = 0
        func newline() {
            out.append(UInt8(ascii: "\n"))
            out.append(contentsOf: repeatElement(UInt8(ascii: " "), count: indent * 2))
        }
        func nextSignificant(after position: Int) -> UInt8? {
            var cursor = position + 1
            while cursor < bytes.count {
                let byte = bytes[cursor]
                if byte != 0x20, byte != 0x0A, byte != 0x0D, byte != 0x09 { return byte }
                cursor += 1
            }
            return nil
        }
        while index < bytes.count, out.count < limit {
            let byte = bytes[index]
            if inString {
                out.append(byte)
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                index += 1
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
                out.append(byte)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                out.append(byte)
                let close = byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                if nextSignificant(after: index) == close {
                    // Empty container stays on one line.
                    while index + 1 < bytes.count, bytes[index + 1] != close { index += 1 }
                    index += 1
                    out.append(close)
                } else {
                    indent += 1
                    newline()
                }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                indent = max(0, indent - 1)
                newline()
                out.append(byte)
            case UInt8(ascii: ","):
                out.append(byte)
                newline()
            case UInt8(ascii: ":"):
                out.append(contentsOf: [UInt8(ascii: ":"), UInt8(ascii: " ")])
            case 0x20, 0x0A, 0x0D, 0x09:
                break
            default:
                out.append(byte)
            }
            index += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The tree for the Tree view, built only when it is shown. Returns nil when the data isn't JSON.
    static func tree(_ data: Data) -> (root: JSONNode, truncated: Bool)? {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        var counter = 0
        let root = node(key: "root", value: json, counter: &counter)
        return (root, counter >= treeNodeLimit)
    }

    private static func node(key: String, value: Any, counter: inout Int) -> JSONNode {
        counter += 1
        let id = counter
        switch value {
        case let dictionary as [String: Any]:
            var children: [JSONNode] = []
            for name in dictionary.keys.sorted() {
                guard counter < treeNodeLimit else {
                    children.append(JSONNode(id: -id, key: "…", value: "more values not shown", isContainer: false, children: nil))
                    break
                }
                children.append(node(key: name, value: dictionary[name]!, counter: &counter))
            }
            let summary = dictionary.count == 1 ? "1 key" : "\(dictionary.count) keys"
            return JSONNode(id: id, key: key, value: "{ \(summary) }", isContainer: true, children: children)
        case let array as [Any]:
            var children: [JSONNode] = []
            for (offset, element) in array.enumerated() {
                guard counter < treeNodeLimit else {
                    children.append(JSONNode(id: -id, key: "…", value: "more values not shown", isContainer: false, children: nil))
                    break
                }
                children.append(node(key: "[\(offset)]", value: element, counter: &counter))
            }
            let summary = array.count == 1 ? "1 item" : "\(array.count) items"
            return JSONNode(id: id, key: key, value: "[ \(summary) ]", isContainer: true, children: children)
        case let string as String:
            let shown = string.count > 500 ? String(string.prefix(500)) + "…" : string
            return JSONNode(id: id, key: key, value: "\"\(shown)\"", isContainer: false, children: nil)
        case let number as NSNumber:
            let text = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
            return JSONNode(id: id, key: key, value: text, isContainer: false, children: nil)
        case is NSNull:
            return JSONNode(id: id, key: key, value: "null", isContainer: false, children: nil)
        default:
            return JSONNode(id: id, key: key, value: String(describing: value), isContainer: false, children: nil)
        }
    }

    // MARK: Multipart

    /// The `boundary` parameter of a multipart Content-Type (case kept: boundaries are case-sensitive).
    static func multipartBoundary(_ contentType: String) -> String? {
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, pair[0].lowercased() == "boundary" else { continue }
            var value = pair[1]
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            return value.isEmpty || value.utf8.count > 70 ? nil : value   // RFC 2046: at most 70 bytes
        }
        return nil
    }

    static let multipartPartLimit = 200
    static let partPreviewLimit = 64 * 1024

    /// Splits a multipart body into parts. Nil when no delimiter is found.
    static func multipartParts(_ data: Data, boundary: String) -> [MultipartPart]? {
        let delimiter = Data("--\(boundary)".utf8)
        let bytes = [UInt8](data)
        var starts: [Int] = []       // index just past each delimiter
        var search = 0
        let pattern = [UInt8](delimiter)
        while search + pattern.count <= bytes.count {
            guard let found = indexOf(pattern, in: bytes, from: search) else { break }
            // A delimiter starts the body or follows CRLF / LF.
            if found == 0 || bytes[found - 1] == 0x0A {
                starts.append(found)
                if starts.count > multipartPartLimit + 1 { break }
            }
            search = found + pattern.count
        }
        guard !starts.isEmpty else { return nil }
        var parts: [MultipartPart] = []
        for (index, start) in starts.enumerated() {
            var cursor = start + pattern.count
            // "--" after the delimiter closes the body.
            if cursor + 1 < bytes.count, bytes[cursor] == 0x2D, bytes[cursor + 1] == 0x2D { break }
            // Skip the rest of the delimiter line.
            while cursor < bytes.count, bytes[cursor] != 0x0A { cursor += 1 }
            cursor += 1
            guard cursor <= bytes.count else { break }
            var end = index + 1 < starts.count ? starts[index + 1] : bytes.count
            // Drop the CRLF that belongs to the next delimiter.
            if end > cursor, end < bytes.count || index + 1 < starts.count {
                if end - 1 >= cursor, bytes[end - 1] == 0x0A { end -= 1 }
                if end - 1 >= cursor, bytes[end - 1] == 0x0D { end -= 1 }
            }
            guard end >= cursor else { continue }
            let partBytes = Array(bytes[cursor..<end])
            // A part may have no headers: then the blank line comes first.
            let headerEnd: (Int, Int)?
            if partBytes.starts(with: [0x0D, 0x0A]) {
                headerEnd = (0, 2)
            } else if partBytes.first == 0x0A {
                headerEnd = (0, 1)
            } else {
                headerEnd = indexOf([0x0D, 0x0A, 0x0D, 0x0A], in: partBytes, from: 0).map { ($0, 4) }
                    ?? indexOf([0x0A, 0x0A], in: partBytes, from: 0).map { ($0, 2) }
            }
            let headerText: String
            let payload: Data
            if let (position, length) = headerEnd {
                headerText = String(decoding: partBytes[0..<position], as: UTF8.self)
                payload = Data(partBytes[(position + length)...])
            } else {
                headerText = ""
                payload = Data(partBytes)
            }
            parts.append(part(id: parts.count, headerText: headerText, payload: payload))
            if parts.count >= multipartPartLimit { break }
        }
        return parts
    }

    /// Text form of the parts for the Raw tab: headers kept, binary payloads replaced by a placeholder.
    static func multipartSummary(_ parts: [MultipartPart]) -> String {
        parts.map { part in
            let payload: String
            switch part.content {
            case .text(let text), .json(let text, _): payload = text
            case .image(_, let description): payload = "[Image: \(description)]"
            case .binary: payload = "[Binary, \(format(part.size))]"
            }
            return "--- part \(part.id + 1)\n" + part.headerText + "\n\n" + payload + (part.isCut ? "\n[…]" : "")
        }.joined(separator: "\n\n")
    }

    private static func part(id: Int, headerText: String, payload: Data) -> MultipartPart {
        var name: String?
        var filename: String?
        var contentType: String?
        for line in headerText.split(whereSeparator: \.isNewline) {  // "\r\n" is one Character
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let field = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            if field == "content-type" {
                contentType = value
            } else if field == "content-disposition" {
                name = dispositionParameter("name", in: value)
                filename = dispositionParameter("filename", in: value)
            }
        }
        let type = contentType?.lowercased() ?? ""
        let limit = partPreviewLimit
        let content: MultipartPart.Content
        var isCut = false
        if type.hasPrefix("image/") || looksLikeImage(payload), let description = imageDescription(payload) {
            content = .image(payload, description: description)
        } else if (type.contains("json") || payload.first == UInt8(ascii: "{") || payload.first == UInt8(ascii: "[")),
                  (try? JSONSerialization.jsonObject(with: payload, options: [.fragmentsAllowed])) != nil {
            let pretty = prettyJSON(payload, limit: limit)
            isCut = pretty.utf8.count >= limit
            content = .json(pretty, SyntaxHighlighter.attributed(pretty, language: .json))
        } else if !payload.prefix(limit).contains(0), type.hasPrefix("text/") || isUTF8Start(payload.prefix(4096)) {
            // Decoding (not String(data:encoding:)) so a cut in the middle of a character doesn't turn the part into "binary".
            isCut = payload.count > limit
            content = .text(String(decoding: payload.prefix(limit), as: UTF8.self))
        } else {
            content = .binary
        }
        return MultipartPart(id: id, name: name, filename: filename, contentType: contentType, size: payload.count,
                             content: content, headerText: headerText, isCut: isCut)
    }

    /// Valid UTF-8, allowing the sample to end in the middle of a character.
    private static func isUTF8Start(_ sample: Data) -> Bool {
        if sample.isEmpty { return true }
        for drop in 0...min(3, sample.count - 1) where String(data: sample.dropLast(drop), encoding: .utf8) != nil {
            return true
        }
        return false
    }

    private static func dispositionParameter(_ parameter: String, in value: String) -> String? {
        for piece in value.split(separator: ";").dropFirst() {
            let pair = piece.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, pair[0].lowercased() == parameter else { continue }
            var result = pair[1]
            if result.hasPrefix("\""), result.hasSuffix("\""), result.count >= 2 { result = String(result.dropFirst().dropLast()) }
            return result
        }
        return nil
    }

    private static func indexOf(_ pattern: [UInt8], in bytes: [UInt8], from start: Int) -> Int? {
        guard !pattern.isEmpty, bytes.count >= pattern.count else { return nil }
        let first = pattern[0]
        var i = start
        let last = bytes.count - pattern.count
        while i <= last {
            if bytes[i] == first {
                var match = true
                for k in 1..<pattern.count where bytes[i + k] != pattern[k] { match = false; break }
                if match { return i }
            }
            i += 1
        }
        return nil
    }

    // MARK: Images

    /// Images past this many pixels get no preview: decoding them can take gigabytes.
    static let previewPixelLimit = 60_000_000

    /// A downscaled copy for previews, decoded off the main actor. Nil for huge or unreadable images.
    static func thumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0, width * height <= previewPixelLimit else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixelSize, max(width, height)),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func looksLikeImage(_ data: Data) -> Bool {
        let signatures: [[UInt8]] = [[0x89, 0x50, 0x4E, 0x47], [0xFF, 0xD8, 0xFF], [0x47, 0x49, 0x46], [0x52, 0x49, 0x46, 0x46]]
        return signatures.contains { data.starts(with: $0) }
    }

    private static func imageDescription(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let type = (CGImageSourceGetType(source) as String?)?.components(separatedBy: ".").last?.uppercased() ?? "Image"
        return "\(type), \(width) × \(height) px, \(format(data.count))"
    }

    // MARK: Hex

    static func hexDump(_ data: Data) -> String {
        var lines: [String] = []
        lines.reserveCapacity(data.count / 16 + 1)
        let bytes = [UInt8](data)
        let digits = Array("0123456789abcdef")
        var offset = 0
        while offset < bytes.count {
            let row = bytes[offset..<min(offset + 16, bytes.count)]
            var line = String(format: "%08x  ", offset)
            for (i, byte) in row.enumerated() {
                line.append(digits[Int(byte >> 4)])
                line.append(digits[Int(byte & 0x0F)])
                line.append(i == 7 ? "  " : " ")
            }
            if row.count < 16 {
                line += String(repeating: "   ", count: 16 - row.count) + (row.count <= 7 ? " " : "")
            }
            line += " |"
            line += String(row.map { (0x20..<0x7F).contains($0) ? Character(UnicodeScalar($0)) : "." })
            line += "|"
            lines.append(line)
            offset += 16
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Decompression

    /// gzip, deflate (zlib-wrapped or raw) and br. Returns nil for anything else or on corrupt input.
    static func decompress(_ data: Data, encoding: String) -> Data? {
        let last = encoding.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? encoding
        switch last {
        case "gzip", "x-gzip":
            guard let start = gzipPayloadStart(data) else { return nil }
            return inflate(data.dropFirst(start), algorithm: COMPRESSION_ZLIB)
        case "deflate":
            // Usually zlib-wrapped (2-byte header); some servers send raw deflate.
            if data.count > 2, data[data.startIndex] & 0x0F == 8,
               (UInt16(data[data.startIndex]) << 8 | UInt16(data[data.startIndex + 1])) % 31 == 0,
               let inflated = inflate(data.dropFirst(2), algorithm: COMPRESSION_ZLIB) {
                return inflated
            }
            return inflate(data, algorithm: COMPRESSION_ZLIB)
        case "br":
            return inflate(data, algorithm: COMPRESSION_BROTLI)
        default:
            return nil
        }
    }

    private static func gzipPayloadStart(_ data: Data) -> Int? {
        let bytes = [UInt8](data.prefix(1024))
        guard bytes.count >= 10, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0 {
            guard bytes.count >= index + 2 else { return nil }
            index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
        }
        if flags & 0x08 != 0 {
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 0x10 != 0 {
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 0x02 != 0 { index += 2 }
        return index <= data.count ? index : nil
    }

    private static func inflate(_ input: Data, algorithm: compression_algorithm) -> Data? {
        guard !input.isEmpty else { return Data() }
        let source = [UInt8](input)
        let chunk = 64 * 1024
        var output = Data()
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { destination.deallocate() }
        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }
        guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(streamPointer) }
        return source.withUnsafeBufferPointer { buffer -> Data? in
            streamPointer.pointee.src_ptr = buffer.baseAddress!
            streamPointer.pointee.src_size = buffer.count
            while true {
                streamPointer.pointee.dst_ptr = destination
                streamPointer.pointee.dst_size = chunk
                let status = compression_stream_process(streamPointer, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                output.append(destination, count: chunk - streamPointer.pointee.dst_size)
                if output.count > decompressLimit { return output }
                switch status {
                case COMPRESSION_STATUS_OK:
                    // Truncated captures end mid-stream: keep what decoded so far.
                    if streamPointer.pointee.src_size == 0, streamPointer.pointee.dst_size == chunk {
                        return output.isEmpty ? nil : output
                    }
                    continue
                case COMPRESSION_STATUS_END: return output
                default: return output.isEmpty ? nil : output
                }
            }
        }
    }
}
