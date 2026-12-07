import AppKit
import Foundation
import SnifferCore
import Testing
@testable import Sniffer

@MainActor
struct BodyPreviewTests {
    private static let png: Data = {
        let image = NSImage(size: NSSize(width: 4, height: 3), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        return rep.representation(using: .png, properties: [:])!
    }()

    private func body(_ data: Data) -> Body {
        var body = Body()
        body.append([UInt8](data))
        return body
    }

    private func multipart(boundary: String) -> Data {
        var data = Data()
        func add(_ text: String) { data.append(Data(text.utf8)) }
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"caption\"\r\n\r\n")
        add("Hello, plant\r\n")
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"meta\"\r\nContent-Type: application/json\r\n\r\n")
        add("{\"a\":1}\r\n")
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"photo\"; filename=\"leaf.png\"\r\nContent-Type: image/png\r\n\r\n")
        data.append(Self.png)
        add("\r\n")
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"blob\"; filename=\"x.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n")
        data.append(Data([0, 1, 2, 0xFF]))
        add("\r\n--\(boundary)--\r\n")
        return data
    }

    @Test func multipartPartsArePreviewedByType() throws {
        let boundary = "----WebKitFormBoundaryAbC123"
        let headers = [Header(name: "Content-Type", value: "multipart/form-data; boundary=\(boundary)")]
        let presentation = BodyFormatter.present(body(multipart(boundary: boundary)), headers: headers)
        guard case .multipart(let parts, _) = presentation else {
            Issue.record("Expected multipart, got \(presentation)")
            return
        }
        #expect(parts.count == 4)
        #expect(parts[0].name == "caption")
        guard case .text(let caption) = parts[0].content else { Issue.record("caption not text"); return }
        #expect(caption == "Hello, plant")
        guard case .json(let json, _) = parts[1].content else { Issue.record("meta not JSON"); return }
        #expect(json.contains("\"a\": 1"))
        #expect(parts[2].filename == "leaf.png")
        guard case .image(let image, _) = parts[2].content else { Issue.record("photo not image"); return }
        #expect(image == Self.png)
        guard case .binary = parts[3].content else { Issue.record("blob not binary"); return }
        #expect(parts[3].size == 4)
    }

    @Test func quotedBoundaryAndRawSummary() {
        #expect(BodyFormatter.multipartBoundary("multipart/form-data; boundary=\"a b\"") == "a b")
        #expect(BodyFormatter.multipartBoundary("multipart/form-data") == nil)
        let parts = BodyFormatter.multipartParts(multipart(boundary: "xyz"), boundary: "xyz") ?? []
        let summary = BodyFormatter.multipartSummary(parts)
        #expect(summary.contains("name=\"photo\"; filename=\"leaf.png\""))
        #expect(summary.contains("Content-Type: image/png"))
        #expect(summary.contains("[Image: "))
        #expect(summary.contains("[Binary, "))
    }

    @Test func wrongBoundaryFallsBackToText() {
        let headers = [Header(name: "Content-Type", value: "multipart/form-data; boundary=nope")]
        let presentation = BodyFormatter.present(body(Data("just text".utf8)), headers: headers)
        guard case .text = presentation else {
            Issue.record("Expected text fallback")
            return
        }
    }

    @Test func jsonTokensSplitKeysFromValues() {
        let text = #"{"name": "Monthly", "price": 29.99, "ok": true, "x": null, "n": -1e3}"# as NSString
        let tokens = SyntaxHighlighter.tokens(.json, in: text)
        func role(of word: String) -> SyntaxHighlighter.Role? {
            let range = text.range(of: word)
            return tokens.first { $0.0 == range }?.1
        }
        #expect(role(of: "\"name\"") == .key)
        #expect(role(of: "\"Monthly\"") == .string)
        #expect(role(of: "29.99") == .number)
        #expect(role(of: "true") == .literal)
        #expect(role(of: "null") == .literal)
        #expect(role(of: "-1e3") == .number)
    }

    @Test func javascriptTokens() {
        let text = "// note\nfunction onRequest(req) { return { status: 401, body: 'x' } }" as NSString
        let tokens = SyntaxHighlighter.tokens(.javascript, in: text)
        func role(of word: String) -> SyntaxHighlighter.Role? {
            let range = text.range(of: word)
            return tokens.first { $0.0 == range }?.1
        }
        #expect(role(of: "// note") == .comment)
        #expect(role(of: "function") == .keyword)
        #expect(role(of: "return") == .keyword)
        #expect(role(of: "status") == .key)
        #expect(role(of: "401") == .number)
        #expect(role(of: "'x'") == .string)
    }

    @Test func escapedQuotesStayInsideString() {
        let text = #"{"a": "say \"hi\"", "b": 2}"# as NSString
        let tokens = SyntaxHighlighter.tokens(.json, in: text)
        let string = text.range(of: #""say \"hi\"""#)
        #expect(tokens.contains { $0.0 == string && $0.1 == .string })
        #expect(tokens.contains { $0.0 == text.range(of: "\"b\"") && $0.1 == .key })
    }

    @Test func headerlessPartAndCutCyrillicText() throws {
        let long = String(repeating: "привіт ", count: 12_000)   // > 64 KB, 2-byte characters
        var data = Data("--b\r\n\r\n{\"a\":1}\r\n--b\r\nContent-Disposition: form-data; name=\"t\"\r\n\r\n".utf8)
        data.append(Data(long.utf8))
        data.append(Data("\r\n--b--\r\n".utf8))
        let parts = try #require(BodyFormatter.multipartParts(data, boundary: "b"))
        #expect(parts.count == 2)
        guard case .json = parts[0].content else { Issue.record("headerless JSON part not JSON"); return }
        guard case .text(let text) = parts[1].content else { Issue.record("long text part not text"); return }
        #expect(parts[1].isCut)
        #expect(text.hasPrefix("привіт"))
    }

    @Test func thumbnailsAreDownscaledAndHugeImagesSkipped() throws {
        let thumb = try #require(BodyFormatter.thumbnail(Self.png, maxPixelSize: 2))
        #expect(max(thumb.width, thumb.height) <= 2)
        #expect(BodyFormatter.multipartBoundary("multipart/form-data; boundary=" + String(repeating: "a", count: 71)) == nil)
    }
}
