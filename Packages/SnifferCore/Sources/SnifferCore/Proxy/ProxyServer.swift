import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

/// Local HTTP proxy: forwards plain HTTP requests (recording them) and tunnels CONNECT (HTTPS) opaquely.
public final class ProxyServer: Sendable {
    /// Receives every new or changed exchange. Called on NIO event-loop threads.
    public typealias EventSink = @Sendable (Exchange) -> Void

    public static let defaultPort = 9190

    public let port: Int
    private let group: MultiThreadedEventLoopGroup
    private let sink: EventSink
    private let lastID = Mutex(0)
    private let serverChannel = Mutex<Channel?>(nil)

    public init(port: Int = ProxyServer.defaultPort, sink: @escaping EventSink) {
        self.port = port
        self.sink = sink
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    }

    public enum StartError: Error, LocalizedError {
        case portInUse(Int)

        public var errorDescription: String? {
            switch self {
            case .portInUse(let port): "Another app is already listening on port \(port)."
            }
        }
    }

    /// Starts listening on 127.0.0.1 only: the proxy is never reachable from the network.
    public func start() async throws {
        // SO_REUSEADDR lets this bind succeed even when another process listens on *:port, which would
        // silently steal its loopback traffic. Probe first.
        if port != 0, await Self.somethingListens(onPort: port, group: group) {
            throw StartError.portInUse(port)
        }
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 256)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(.maxMessagesPerRead, value: 16)
            .childChannelInitializer { [self] channel in
                channel.eventLoop.makeCompletedFuture {
                    try ProxyConnectionHandler.install(on: channel, server: self)
                }
            }
        let channel = try await bootstrap.bind(host: "127.0.0.1", port: port).get()
        serverChannel.withLock { $0 = channel }
    }

    /// The port actually bound (differs from `port` when `port` is 0).
    public var boundPort: Int? {
        serverChannel.withLock { $0?.localAddress?.port }
    }

    public func stop() async {
        let channel = serverChannel.withLock { channel in
            defer { channel = nil }
            return channel
        }
        try? await channel?.close()
    }

    private static func somethingListens(onPort port: Int, group: EventLoopGroup) async -> Bool {
        do {
            let channel = try await ClientBootstrap(group: group)
                .connectTimeout(.milliseconds(300))
                .connect(host: "127.0.0.1", port: port)
                .get()
            try? await channel.close()
            return true
        } catch {
            return false
        }
    }

    func nextID() -> Int {
        lastID.withLock { id in
            id += 1
            return id
        }
    }

    func emit(_ exchange: Exchange) {
        sink(exchange)
    }

    var eventSink: EventSink { sink }

    deinit {
        group.shutdownGracefully { _ in }
    }
}
