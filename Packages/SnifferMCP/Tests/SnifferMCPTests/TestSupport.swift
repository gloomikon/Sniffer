import Darwin
import Foundation
import Synchronization
@testable import SnifferControl

/// A short socket path in a fresh directory (Unix socket paths max out at 103 bytes).
struct TempSocket {
    let directory: String
    let path: String

    init() {
        let base = "/tmp/snf-\(UUID().uuidString.prefix(8))"
        directory = base + "/control"
        path = directory + "/control.sock"
    }

    func cleanUp() {
        try? FileManager.default.removeItem(atPath: (directory as NSString).deletingLastPathComponent)
    }
}

struct TestHandler: ControlHandler {
    func handle(method: String, params: JSONValue) async throws -> JSONValue {
        switch method {
        case "echo": return params
        case "slow":
            try await Task.sleep(for: .milliseconds(400))
            return "slow"
        case "fast": return "fast"
        case "hang":
            try await Task.sleep(for: .seconds(5))
            return "late"
        case "refuse": throw ControlError.refused("Enabling agent rules is off in Sniffer → Settings")
        case "big": return .string(String(repeating: "a", count: 5000))
        default: throw ControlError.methodNotFound(method)
        }
    }
}

final class Box<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    var value: Value { storage.withLock { $0 } }
    func mutate(_ body: (inout Value) -> Void) { storage.withLock { body(&$0) } }
}

/// A bare socket connection that sends raw bytes and collects raw lines, for protocol-level tests.
final class RawConnection {
    let fd: Int32

    init(path: String) throws {
        fd = try UnixSocket.makeSocket()
        try UnixSocket.connect(fd, path: path)
    }

    deinit { close(fd) }

    func send(_ string: String) throws { try UnixSocket.writeAll(fd, Data(string.utf8)) }
    func send(_ data: Data) throws { try UnixSocket.writeAll(fd, data) }

    /// Reads until `count` lines arrived, EOF, or the timeout. Returns the lines and whether EOF was seen.
    func readLines(count: Int, timeout: Double = 3) -> (lines: [String], eof: Bool) {
        var buffer = Data()
        var lines: [String] = []
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 65536)
        while lines.count < count {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return (lines, false) }
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pollFD, 1, Int32(remaining * 1000)) > 0 else { return (lines, false) }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return (lines, true) }
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
        }
        return (lines, false)
    }

    /// True if the peer closed the connection within the timeout.
    func waitForEOF(timeout: Double = 3) -> Bool {
        readLines(count: Int.max, timeout: timeout).eof
    }
}

func decodeResponse(_ line: String) throws -> RPCResponse {
    try ControlCoding.makeDecoder().decode(RPCResponse.self, from: Data(line.utf8))
}
