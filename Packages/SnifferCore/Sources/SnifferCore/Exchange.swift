import Foundation

/// One captured request/response pair, or one opaque CONNECT tunnel.
public struct Exchange: Sendable, Identifiable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Plain HTTP request seen in full.
        case http
        /// HTTPS tunnel that was not decoded: only host, port and byte counts are known.
        case tunnel
    }

    public enum State: Sendable, Hashable {
        case active
        case completed
        case failed(String)
    }

    public let id: Int
    public let kind: Kind
    public let startedAt: Date
    public var state: State

    public var method: String
    public var url: String
    public var host: String
    public var port: Int

    public var requestHeaders: [Header]
    public var requestBody: Body

    public var statusCode: Int?
    public var responseHeaders: [Header]
    public var responseBody: Body

    /// Time from the request's arrival to the end of the response (or tunnel close).
    public var duration: TimeInterval?
    /// Bytes sent to / received from the server. For tunnels these are raw TLS bytes.
    public var bytesUp: Int
    public var bytesDown: Int

    public init(id: Int, kind: Kind, startedAt: Date, method: String, url: String, host: String, port: Int) {
        self.id = id
        self.kind = kind
        self.startedAt = startedAt
        self.state = .active
        self.method = method
        self.url = url
        self.host = host
        self.port = port
        self.requestHeaders = []
        self.requestBody = Body()
        self.statusCode = nil
        self.responseHeaders = []
        self.responseBody = Body()
        self.duration = nil
        self.bytesUp = 0
        self.bytesDown = 0
    }
}

public struct Header: Sendable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// A captured body, kept in memory up to `Body.captureLimit` bytes.
public struct Body: Sendable, Hashable {
    /// Per-body capture cap. Bytes past it are still forwarded, just not kept.
    public static let captureLimit = 10 * 1024 * 1024

    public private(set) var data = Data()
    /// Total size seen on the wire, including bytes not kept.
    public private(set) var totalSize = 0

    public var isTruncated: Bool { totalSize > data.count }

    public init() {}

    public mutating func append(_ bytes: some Collection<UInt8>) {
        totalSize += bytes.count
        let room = Body.captureLimit - data.count
        guard room > 0 else { return }
        data.append(contentsOf: bytes.prefix(room))
    }
}
