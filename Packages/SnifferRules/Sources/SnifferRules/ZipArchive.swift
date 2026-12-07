import Compression
import Foundation

/// A minimal ZIP reader and writer for rule archives. Stored and deflated entries only, no ZIP64,
/// no encryption. The reader never touches the file system: entries are validated and inflated
/// into memory with hard limits, so a hostile archive can't write outside a folder, plant a
/// symlink or fill the disk.
enum ZipArchive {
    struct Entry: Equatable {
        var path: String
        var data: Data
    }

    struct Limits {
        /// Largest archive file accepted, compressed.
        var maxArchiveBytes = 50 * 1024 * 1024
        /// Largest total of all inflated entries.
        var maxTotalBytes = 50 * 1024 * 1024
        var maxEntries = 1000
    }

    enum ZipError: Error, Equatable, CustomStringConvertible {
        case tooLarge(String)
        case malformed(String)
        case unsafePath(String)
        case symlink(String)
        case unsupported(String)
        case checksum(String)

        var description: String {
            switch self {
            case .tooLarge(let m): "The archive is too large: \(m)"
            case .malformed(let m): "The archive is damaged or not a ZIP file: \(m)"
            case .unsafePath(let p): "The archive contains an unsafe path: \(p.debugDescription)"
            case .symlink(let p): "The archive contains a symbolic link: \(p.debugDescription)"
            case .unsupported(let m): "The archive uses an unsupported feature: \(m)"
            case .checksum(let p): "The archive is damaged (checksum mismatch): \(p)"
            }
        }
    }

    // MARK: Writing

    /// A ZIP with the given entries, deflated, Unix permissions 0644, UTF-8 names.
    static func write(_ entries: [Entry], date: Date = Date()) throws -> Data {
        var out = Data()
        var central = Data()
        let (dosTime, dosDate) = dosDateTime(date)
        for entry in entries {
            let name = Data(entry.path.utf8)
            let crc = CRC32.checksum(entry.data)
            let deflated = try deflate(entry.data)
            // Store when deflate doesn't help (images, tiny files).
            let useDeflate = deflated.count < entry.data.count
            let payload = useDeflate ? deflated : entry.data
            let method: UInt16 = useDeflate ? 8 : 0
            guard out.count < Int(UInt32.max), payload.count < Int(UInt32.max), entry.data.count < Int(UInt32.max) else {
                throw ZipError.tooLarge("entry \(entry.path) is over 4 GB")
            }
            let offset = UInt32(out.count)

            var local = Data()
            local.le32(0x0403_4B50)
            local.le16(20)                    // version needed
            local.le16(0x0800)                // flags: UTF-8 names
            local.le16(method)
            local.le16(dosTime)
            local.le16(dosDate)
            local.le32(crc)
            local.le32(UInt32(payload.count))
            local.le32(UInt32(entry.data.count))
            local.le16(UInt16(name.count))
            local.le16(0)                     // extra length
            out.append(local)
            out.append(name)
            out.append(payload)

            central.le32(0x0201_4B50)
            central.le16(0x0314)              // made by: Unix, spec 2.0
            central.le16(20)
            central.le16(0x0800)
            central.le16(method)
            central.le16(dosTime)
            central.le16(dosDate)
            central.le32(crc)
            central.le32(UInt32(payload.count))
            central.le32(UInt32(entry.data.count))
            central.le16(UInt16(name.count))
            central.le16(0)                   // extra
            central.le16(0)                   // comment
            central.le16(0)                   // disk
            central.le16(0)                   // internal attributes
            central.le32(UInt32(0o100644) << 16) // regular file, rw-r--r--
            central.le32(offset)
            central.append(name)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        var end = Data()
        end.le32(0x0605_4B50)
        end.le16(0)
        end.le16(0)
        end.le16(UInt16(entries.count))
        end.le16(UInt16(entries.count))
        end.le32(UInt32(central.count))
        end.le32(centralOffset)
        end.le16(0)
        out.append(end)
        return out
    }

    // MARK: Reading

    /// All file entries, validated and inflated. Directory entries, `__MACOSX/` and `.DS_Store`
    /// are skipped. Throws on anything unsafe instead of skipping it.
    static func read(_ data: Data, limits: Limits = Limits()) throws -> [Entry] {
        guard data.count <= limits.maxArchiveBytes else {
            throw ZipError.tooLarge("\(data.count / 1_048_576) MB, the limit is \(limits.maxArchiveBytes / 1_048_576) MB")
        }
        let bytes = [UInt8](data)
        guard let eocd = findEndOfCentralDirectory(bytes) else { throw ZipError.malformed("no end of central directory") }
        let count = Int(bytes.u16(eocd + 10))
        let centralSize = Int(bytes.u32(eocd + 12))
        let centralOffset = Int(bytes.u32(eocd + 16))
        if bytes.u16(eocd + 4) != 0 || bytes.u16(eocd + 6) != 0 { throw ZipError.unsupported("multi-part archives") }
        if count == 0xFFFF || centralOffset == 0xFFFF_FFFF { throw ZipError.unsupported("ZIP64") }
        guard count <= limits.maxEntries else { throw ZipError.tooLarge("\(count) files, the limit is \(limits.maxEntries)") }
        guard centralOffset + centralSize <= eocd else { throw ZipError.malformed("central directory out of bounds") }

        var entries: [Entry] = []
        var seen = Set<String>()
        var total = 0
        var p = centralOffset
        for _ in 0..<count {
            guard p + 46 <= eocd, bytes.u32(p) == 0x0201_4B50 else { throw ZipError.malformed("bad central directory entry") }
            let madeBy = bytes.u16(p + 4)
            let flags = bytes.u16(p + 8)
            let method = bytes.u16(p + 10)
            let crc = bytes.u32(p + 16)
            let compressedSize = Int(bytes.u32(p + 20))
            let size = Int(bytes.u32(p + 24))
            let nameLength = Int(bytes.u16(p + 28))
            let extraLength = Int(bytes.u16(p + 30))
            let commentLength = Int(bytes.u16(p + 32))
            let external = bytes.u32(p + 38)
            let localOffset = Int(bytes.u32(p + 42))
            guard p + 46 + nameLength <= eocd else { throw ZipError.malformed("name out of bounds") }
            let rawName = Array(bytes[(p + 46)..<(p + 46 + nameLength)])
            p += 46 + nameLength + extraLength + commentLength

            guard let name = String(bytes: rawName, encoding: .utf8) else { throw ZipError.unsafePath("non-UTF-8 name") }
            if flags & 0x0001 != 0 { throw ZipError.unsupported("encrypted entry \(name)") }
            // Unix mode lives in the high 16 bits when the archive was made on Unix (madeBy high byte 3).
            if madeBy >> 8 == 3 {
                let mode = external >> 16
                if mode & 0o170000 == 0o120000 { throw ZipError.symlink(name) }
            }
            try checkPath(name)
            let isDirectory = name.hasSuffix("/")
            if isDirectory || isJunk(name) { continue }
            guard seen.insert(name.lowercased()).inserted else { throw ZipError.malformed("duplicate entry \(name)") }
            guard method == 0 || method == 8 else { throw ZipError.unsupported("compression method \(method) in \(name)") }
            // Never trust declared sizes alone; they're checked again while inflating.
            guard total + size <= limits.maxTotalBytes else {
                throw ZipError.tooLarge("contents over \(limits.maxTotalBytes / 1_048_576) MB")
            }

            guard localOffset + 30 <= bytes.count, bytes.u32(localOffset) == 0x0403_4B50 else {
                throw ZipError.malformed("bad local header for \(name)")
            }
            let localName = Int(bytes.u16(localOffset + 26))
            let localExtra = Int(bytes.u16(localOffset + 28))
            let start = localOffset + 30 + localName + localExtra
            guard start + compressedSize <= centralOffset, start <= bytes.count else {
                throw ZipError.malformed("data out of bounds for \(name)")
            }
            let payload = bytes[start..<(start + compressedSize)]
            let content: Data
            if method == 0 {
                guard compressedSize == size else { throw ZipError.malformed("size mismatch for \(name)") }
                content = Data(payload)
            } else {
                content = try inflate(Data(payload), expected: size, limit: limits.maxTotalBytes - total, name: name)
            }
            guard content.count == size else { throw ZipError.malformed("size mismatch for \(name)") }
            guard CRC32.checksum(content) == crc else { throw ZipError.checksum(name) }
            total += content.count
            entries.append(Entry(path: name, data: content))
        }
        return entries
    }

    /// Relative, `/`-separated, no `..`, `.` or empty components, no NUL, no backslash, no drive letter.
    static func checkPath(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 512 else { throw ZipError.unsafePath(name) }
        // Bytes, not Characters: "/\u{301}" is one Character that `hasPrefix("/")` would miss.
        let bytes = Array(name.utf8)
        if bytes.first == UInt8(ascii: "/") || bytes.first == UInt8(ascii: "~")
            || bytes.contains(UInt8(ascii: "\\")) || bytes.contains(0) {
            throw ZipError.unsafePath(name)
        }
        if bytes.count >= 2, bytes[1] == UInt8(ascii: ":") { throw ZipError.unsafePath(name) }
        let trimmed = bytes.last == UInt8(ascii: "/") ? bytes.dropLast() : bytes[...]
        for component in trimmed.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false) {
            if component.isEmpty || component.elementsEqual([UInt8(ascii: ".")]) || component.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")]) {
                throw ZipError.unsafePath(name)
            }
            if component.contains(where: { $0 < 0x20 || $0 == 0x7F }) { throw ZipError.unsafePath(name) }
        }
    }

    /// Finder and macOS leftovers that carry no rules.
    private static func isJunk(_ name: String) -> Bool {
        name.hasPrefix("__MACOSX/") || name == ".DS_Store" || name.hasSuffix("/.DS_Store")
    }

    private static func findEndOfCentralDirectory(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 22 else { return nil }
        let lowest = max(0, bytes.count - 22 - 0xFFFF)
        var i = bytes.count - 22
        while i >= lowest {
            if bytes.u32(i) == 0x0605_4B50 { return i }
            i -= 1
        }
        return nil
    }

    // MARK: Deflate

    private static func deflate(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        return try process(data, operation: COMPRESSION_STREAM_ENCODE, limit: Int.max, name: "")
    }

    private static func inflate(_ data: Data, expected: Int, limit: Int, name: String) throws -> Data {
        if data.isEmpty { return Data() }
        // One byte over the declared size is enough to prove the header lied.
        let out = try process(data, operation: COMPRESSION_STREAM_DECODE, limit: min(limit, expected) + 1, name: name)
        if out.count > limit { throw ZipError.tooLarge("contents over the limit") }
        return out
    }

    /// Raw DEFLATE (`COMPRESSION_ZLIB` is RFC 1951 without a zlib header) with an output cap.
    private static func process(_ input: Data, operation: compression_stream_operation, limit: Int, name: String) throws -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipError.malformed("compression unavailable")
        }
        defer { compression_stream_destroy(stream) }
        let chunk = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buffer.deallocate() }
        var output = Data()
        return try input.withUnsafeBytes { raw -> Data in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return Data() }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = input.count
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = chunk
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.pointee.dst_size
                output.append(buffer, count: produced)
                if output.count > limit { return output }
                switch status {
                case COMPRESSION_STATUS_END:
                    return output
                case COMPRESSION_STATUS_OK:
                    // No progress with input left means truncated data.
                    if produced == 0, stream.pointee.src_size == 0 { throw ZipError.malformed("truncated data in \(name)") }
                default:
                    throw ZipError.malformed("can't inflate \(name)")
                }
            }
        }
    }

    private static func dosDateTime(_ date: Date) -> (UInt16, UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, c.year ?? 1980))
        let time = UInt16((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2)
        let day = UInt16((year - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
        return (time, day)
    }
}

// MARK: - CRC-32 (IEEE, as in ZIP)

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for byte in raw {
                crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - Little-endian helpers

private extension Data {
    mutating func le16(_ v: UInt16) {
        append(UInt8(v & 0xFF))
        append(UInt8(v >> 8))
    }

    mutating func le32(_ v: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { append(UInt8((v >> UInt32(shift)) & 0xFF)) }
    }
}

private extension [UInt8] {
    func u16(_ i: Int) -> UInt16 {
        guard i + 2 <= count else { return 0 }
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func u32(_ i: Int) -> UInt32 {
        guard i + 4 <= count else { return 0 }
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
