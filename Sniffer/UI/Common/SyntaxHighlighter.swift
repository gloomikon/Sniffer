#if canImport(AppKit)
import AppKit
typealias SyntaxColor = NSColor
#else
import UIKit
typealias SyntaxColor = UIColor
#endif

/// Languages `CodeTextView` can color.
nonisolated enum SyntaxLanguage: Sendable {
    case json
    case javascript

    /// JSON when the text starts like a JSON object or array, else nil.
    static func guessJSON(_ text: String) -> SyntaxLanguage? {
        let first = text.utf8.first { $0 != 32 && $0 != 9 && $0 != 10 && $0 != 13 }
        return first == UInt8(ascii: "{") || first == UInt8(ascii: "[") ? .json : nil
    }
}

/// One-pass, allocation-light tokenizer that colors JSON and JavaScript text in an NSTextStorage.
/// Not a parser: it only needs to look right, and must stay fast on multi-megabyte bodies.
nonisolated enum SyntaxHighlighter {
    /// Bigger texts stay plain: coloring a huge body costs more than it helps.
    static let maxLength = 1_000_000

    enum Role { case key, string, number, literal, keyword, comment, punctuation }

    static func color(for role: Role) -> SyntaxColor {
        switch role {
        case .key: keyColor
        case .string: stringColor
        case .number: numberColor
        case .literal, .keyword: keywordColor
        case .comment: commentColor
        case .punctuation: secondaryText
        }
    }

    #if canImport(AppKit)
    private static let plainText = NSColor.labelColor
    private static let secondaryText = NSColor.secondaryLabelColor
    #else
    private static let plainText = UIColor.label
    private static let secondaryText = UIColor.secondaryLabel
    #endif

    // Xcode-like palette, tuned for both appearances.
    private static let keyColor = dynamic(light: 0x0E5A8A, dark: 0x6BDFFF)
    private static let stringColor = dynamic(light: 0xC41A16, dark: 0xFC6A5D)
    private static let numberColor = dynamic(light: 0x1C00CF, dark: 0xD0BF69)
    private static let keywordColor = dynamic(light: 0x9B2393, dark: 0xFC5FA3)
    private static let commentColor = dynamic(light: 0x5D6C79, dark: 0x7F8C98)

    private static func dynamic(light: Int, dark: Int) -> SyntaxColor {
        func rgb(_ v: Int) -> SyntaxColor {
            let red = CGFloat((v >> 16) & 0xFF) / 255, green = CGFloat((v >> 8) & 0xFF) / 255, blue = CGFloat(v & 0xFF) / 255
            #if canImport(AppKit)
            return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
            #else
            return UIColor(red: red, green: green, blue: blue, alpha: 1)
            #endif
        }
        #if canImport(AppKit)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgb(dark) : rgb(light)
        }
        #else
        return UIColor { $0.userInterfaceStyle == .dark ? rgb(dark) : rgb(light) }
        #endif
    }

    /// Colors the whole storage. Always resets the foreground first (also when the text is too big to color),
    /// so it can run again after an edit and never leaves a stale color behind.
    static func apply(_ language: SyntaxLanguage?, to storage: NSTextStorage) {
        let length = storage.length
        guard length > 0 else { return }
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: plainText, range: NSRange(location: 0, length: length))
        if let language, length <= maxLength {
            for (range, role) in tokens(language, in: storage.string as NSString) {
                storage.addAttribute(.foregroundColor, value: color(for: role), range: range)
            }
        }
        storage.endEditing()
    }

    /// A colored AttributedString for short SwiftUI previews (multipart parts).
    static func attributed(_ text: String, language: SyntaxLanguage) -> AttributedString {
        let storage = NSTextStorage(string: text)
        apply(language, to: storage)
        #if canImport(AppKit)
        return (try? AttributedString(storage, including: \.appKit)) ?? AttributedString(text)
        #else
        return (try? AttributedString(storage, including: \.uiKit)) ?? AttributedString(text)
        #endif
    }

    static func tokens(_ language: SyntaxLanguage, in text: NSString) -> [(NSRange, Role)] {
        let length = text.length
        var buffer = [unichar](repeating: 0, count: length)
        text.getCharacters(&buffer, range: NSRange(location: 0, length: length))
        return buffer.withUnsafeBufferPointer { chars in
            switch language {
            case .json: jsonTokens(chars)
            case .javascript: jsTokens(chars)
            }
        }
    }

    // MARK: Scanning helpers

    private static func isDigit(_ c: unichar) -> Bool { c >= 48 && c <= 57 }
    private static func isIdentStart(_ c: unichar) -> Bool {
        (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36
    }
    private static func isIdent(_ c: unichar) -> Bool { isIdentStart(c) || isDigit(c) }
    private static func isSpace(_ c: unichar) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }

    /// Index just past the closing quote (or the end of the line/text if unterminated).
    private static func scanString(_ s: UnsafeBufferPointer<unichar>, from start: Int, quote: unichar) -> Int {
        var i = start + 1
        while i < s.count {
            let c = s[i]
            if c == 92 { i += 2; continue }          // backslash escape
            if c == quote { return i + 1 }
            if c == 10, quote != 96 { return i }     // newline ends a broken non-template string
            i += 1
        }
        return s.count
    }

    private static func scanNumber(_ s: UnsafeBufferPointer<unichar>, from start: Int) -> Int {
        var i = start
        if i < s.count, s[i] == 45 { i += 1 }        // minus
        while i < s.count {
            let c = s[i]
            if isDigit(c) || c == 46 || c == 101 || c == 69 || c == 43 || c == 45 || c == 120 || c == 95
                || (c >= 97 && c <= 102) || (c >= 65 && c <= 70) {
                // digits, '.', e/E, +/-, hex digits, 0x, numeric separators
                if (c == 43 || c == 45), i > start, !(s[i - 1] == 101 || s[i - 1] == 69) { break }
                i += 1
            } else { break }
        }
        return i
    }

    // MARK: JSON

    private static func jsonTokens(_ s: UnsafeBufferPointer<unichar>) -> [(NSRange, Role)] {
        var out: [(NSRange, Role)] = []
        out.reserveCapacity(s.count / 6)
        var i = 0
        while i < s.count {
            let c = s[i]
            if c == 34 {
                let end = scanString(s, from: i, quote: 34)
                var j = end
                while j < s.count, isSpace(s[j]) { j += 1 }
                let isKey = j < s.count && s[j] == 58
                out.append((NSRange(location: i, length: end - i), isKey ? .key : .string))
                i = end
            } else if isDigit(c) || (c == 45 && i + 1 < s.count && isDigit(s[i + 1])) {
                let end = scanNumber(s, from: i)
                out.append((NSRange(location: i, length: end - i), .number))
                i = end
            } else if isIdentStart(c) {
                var end = i + 1
                while end < s.count, isIdent(s[end]) { end += 1 }
                out.append((NSRange(location: i, length: end - i), .literal))   // true / false / null
                i = end
            } else if c == 123 || c == 125 || c == 91 || c == 93 || c == 58 || c == 44 {
                out.append((NSRange(location: i, length: 1), .punctuation))
                i += 1
            } else {
                i += 1
            }
        }
        return out
    }

    // MARK: JavaScript

    private static let jsKeywords: Set<String> = [
        "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do",
        "else", "export", "extends", "false", "finally", "for", "function", "if", "import", "in", "instanceof",
        "let", "new", "null", "of", "return", "static", "super", "switch", "this", "throw", "true", "try",
        "typeof", "undefined", "var", "void", "while", "yield",
    ]

    private static func jsTokens(_ s: UnsafeBufferPointer<unichar>) -> [(NSRange, Role)] {
        var out: [(NSRange, Role)] = []
        var i = 0
        while i < s.count {
            let c = s[i]
            if c == 47, i + 1 < s.count, s[i + 1] == 47 {               // // comment
                var end = i + 2
                while end < s.count, s[end] != 10 { end += 1 }
                out.append((NSRange(location: i, length: end - i), .comment))
                i = end
            } else if c == 47, i + 1 < s.count, s[i + 1] == 42 {        // /* comment */
                var end = i + 2
                while end + 1 < s.count, !(s[end] == 42 && s[end + 1] == 47) { end += 1 }
                end = min(end + 2, s.count)
                out.append((NSRange(location: i, length: end - i), .comment))
                i = end
            } else if c == 34 || c == 39 || c == 96 {
                let end = scanString(s, from: i, quote: c)
                out.append((NSRange(location: i, length: end - i), .string))
                i = end
            } else if isDigit(c) {
                let end = scanNumber(s, from: i)
                out.append((NSRange(location: i, length: end - i), .number))
                i = end
            } else if isIdentStart(c) {
                var end = i + 1
                while end < s.count, isIdent(s[end]) { end += 1 }
                let word = String(utf16CodeUnits: Array(s[i..<end]), count: end - i)
                if jsKeywords.contains(word) {
                    out.append((NSRange(location: i, length: end - i), .keyword))
                } else {
                    // An object key: `name:` (but not `a ? b : c`, which rarely matters for coloring).
                    var j = end
                    while j < s.count, s[j] == 32 || s[j] == 9 { j += 1 }
                    if j < s.count, s[j] == 58, !(j + 1 < s.count && s[j + 1] == 58) {
                        out.append((NSRange(location: i, length: end - i), .key))
                    }
                }
                i = end
            } else {
                i += 1
            }
        }
        return out
    }
}
