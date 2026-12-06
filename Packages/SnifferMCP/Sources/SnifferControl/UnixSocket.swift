import Darwin
import Foundation

/// Thin BSD-socket helpers for `AF_UNIX` stream sockets.
enum UnixSocket {
    struct SystemError: Error, CustomStringConvertible {
        let operation: String
        let code: Int32
        var description: String { "\(operation): \(String(cString: strerror(code))) (errno \(code))" }
    }

    static func makeAddress(path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else {
            throw SystemError(operation: "socket path too long (\(bytes.count) bytes, max \(capacity - 1))", code: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    /// A new stream socket with `SO_NOSIGPIPE` and close-on-exec set.
    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SystemError(operation: "socket", code: errno) }
        configure(fd)
        return fd
    }

    static func configure(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func setSendTimeout(_ fd: Int32, seconds: Double) {
        var timeout = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func connect(_ fd: Int32, path: String) throws {
        var address = try makeAddress(path: path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw SystemError(operation: "connect", code: errno) }
    }

    static func bind(_ fd: Int32, path: String) throws {
        var address = try makeAddress(path: path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw SystemError(operation: "bind", code: errno) }
    }

    /// Writes all bytes; fails on error or send timeout.
    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(fd, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SystemError(operation: "write", code: errno)
                }
                remaining -= written
                pointer += written
            }
        }
    }

    /// The uid of the process on the other end of a connected socket.
    static func peerUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return uid
    }

    /// Splits complete `\n`-terminated lines out of a growing buffer. Bytes are scanned once.
    struct LineBuffer {
        private var storage = Data()
        /// Offset (from `storage.startIndex`) up to which no newline exists.
        private var scanned = 0
        let maxLineBytes: Int

        init(maxLineBytes: Int) { self.maxLineBytes = maxLineBytes }

        enum Next { case line(Data), needMore, tooLarge }

        mutating func append(_ bytes: UnsafeRawBufferPointer) { storage.append(contentsOf: bytes) }

        mutating func next() -> Next {
            let searchStart = storage.index(storage.startIndex, offsetBy: scanned)
            if let newline = storage[searchStart...].firstIndex(of: 0x0A) {
                let line = storage[storage.startIndex..<newline]
                if line.count > maxLineBytes { return .tooLarge }
                let result = Data(line)
                storage = Data(storage[storage.index(after: newline)...])
                scanned = 0
                return .line(result)
            }
            scanned = storage.count
            return storage.count > maxLineBytes ? .tooLarge : .needMore
        }
    }
}

extension Data {
    /// True when the line is empty or only whitespace (blank lines are skipped, not errors).
    var isBlankLine: Bool {
        allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
    }
}
