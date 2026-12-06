import Darwin
import Foundation

/// Anything that can perform a control call. `ControlClient` in production, a fake in tests.
public protocol ControlCalling: Sendable {
    func call(method: String, params: JSONValue) async throws -> JSONValue
}

public enum ControlClientError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    /// No socket, or nobody listening on it.
    case appNotRunning
    case timedOut(seconds: Double)
    /// The socket is served by a process of another user.
    case untrustedPeer
    /// The app closed the connection without answering.
    case connectionClosed
    case responseTooLarge
    case badResponse(String)
    /// The app answered with a JSON-RPC error.
    case remote(RPCError)
    case system(String)

    public var description: String {
        switch self {
        case .appNotRunning: "Sniffer is not running or MCP access is off in Sniffer → Settings."
        case .timedOut(let seconds): "Sniffer did not answer within \(Int(seconds)) s."
        case .untrustedPeer: "The control socket is served by another user's process; refusing to talk to it."
        case .connectionClosed: "Sniffer closed the connection without answering."
        case .responseTooLarge: "Sniffer's answer is too large."
        case .badResponse(let reason): "Sniffer sent an invalid answer: \(reason)"
        case .remote(let error): error.message
        case .system(let message): "Control socket error: \(message)"
        }
    }

    public var errorDescription: String? { description }
}

/// Connects to the running app's control socket. One short-lived connection per call,
/// so an app restart between calls needs no reconnect logic.
public struct ControlClient: ControlCalling {
    public let socketPath: String
    public let timeout: Duration
    public let maxMessageBytes: Int

    public init(
        socketPath: String = ControlPaths.defaultSocketPath,
        timeout: Duration = .seconds(30),
        maxMessageBytes: Int = ControlLimits.maxMessageBytes
    ) {
        self.socketPath = socketPath
        self.timeout = timeout
        self.maxMessageBytes = maxMessageBytes
    }

    public func call(method: String, params: JSONValue) async throws -> JSONValue {
        let request = RPCRequest(id: 1, method: method, params: params)
        let path = socketPath
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let limit = maxMessageBytes
        // Blocking socket I/O runs on a GCD thread, not on the cooperative pool.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.perform(request, path: path, timeoutSeconds: seconds, maxMessageBytes: limit)
                })
            }
        }
    }

    /// Typed convenience: encodes `params`, decodes the result.
    public func call<Params: Encodable, Result: Decodable>(
        _ method: ControlMethod, params: Params, as type: Result.Type = Result.self
    ) async throws -> Result {
        let value = try await call(method: method.rawValue, params: JSONValue(encoding: params))
        do {
            return try value.decode(as: Result.self)
        } catch {
            throw ControlClientError.badResponse("\(error)")
        }
    }

    private static func perform(_ request: RPCRequest, path: String, timeoutSeconds: Double, maxMessageBytes: Int) throws -> JSONValue {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let fd: Int32
        do { fd = try UnixSocket.makeSocket() } catch { throw ControlClientError.system("\(error)") }
        defer { close(fd) }

        do {
            try UnixSocket.connect(fd, path: path)
        } catch let error as UnixSocket.SystemError {
            switch error.code {
            case ENOENT, ECONNREFUSED, ENOTDIR: throw ControlClientError.appNotRunning
            default: throw ControlClientError.system(error.description)
            }
        }
        guard UnixSocket.peerUID(fd) == getuid() else { throw ControlClientError.untrustedPeer }

        UnixSocket.setSendTimeout(fd, seconds: max(timeoutSeconds, 0.001))
        let line: Data
        do { line = try RPCLine.encode(request) } catch { throw ControlClientError.badResponse("cannot encode request: \(error)") }
        guard line.count <= maxMessageBytes else { throw ControlClientError.system("request too large") }
        do {
            try UnixSocket.writeAll(fd, line)
        } catch let error as UnixSocket.SystemError {
            if error.code == EAGAIN { throw ControlClientError.timedOut(seconds: timeoutSeconds) }
            throw ControlClientError.connectionClosed
        }

        var buffer = UnixSocket.LineBuffer(maxLineBytes: maxMessageBytes)
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            switch buffer.next() {
            case .tooLarge:
                throw ControlClientError.responseTooLarge
            case .line(let data):
                if data.isBlankLine { continue }
                let response: RPCResponse
                do {
                    response = try ControlCoding.makeDecoder().decode(RPCResponse.self, from: data)
                } catch {
                    throw ControlClientError.badResponse("not a JSON-RPC response")
                }
                switch response.outcome {
                case .failure(let error): throw ControlClientError.remote(error)
                case .success(let result):
                    guard response.id == request.id else { throw ControlClientError.badResponse("unexpected response id") }
                    return result
                }
            case .needMore:
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw ControlClientError.timedOut(seconds: timeoutSeconds) }
                var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pollFD, 1, Int32(min(remaining * 1000, Double(Int32.max)).rounded(.up)))
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw ControlClientError.system("poll: errno \(errno)")
                }
                if ready == 0 { throw ControlClientError.timedOut(seconds: timeoutSeconds) }
                let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ControlClientError.connectionClosed
                }
                if count == 0 { throw ControlClientError.connectionClosed }
                chunk.withUnsafeBytes { buffer.append(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            }
        }
    }
}
