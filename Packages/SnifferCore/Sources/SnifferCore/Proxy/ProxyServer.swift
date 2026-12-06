import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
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
    private let interception = Mutex(Interception())
    private let upstreamTrustRoots: NIOSSLTrustRoots
    private let upstreamTLS = Mutex<NIOSSLContext?>(nil)
    private let clientResolver: ClientResolver?

    /// What to decode inside CONNECT tunnels, and how to rewrite traffic. Changes apply to new connections.
    public struct Interception: Sendable {
        /// Signs leaf certificates. Without it every CONNECT stays an opaque tunnel.
        public var authority: CertificateAuthority?
        /// Hosts whose HTTPS is decoded (the rest are tunnelled untouched).
        public var shouldDecode: @Sendable (String) -> Bool
        /// Rules (Map Local, scripts). Nil: traffic passes unchanged.
        public var interceptor: (any TrafficInterceptor)?

        public init(
            authority: CertificateAuthority? = nil,
            shouldDecode: @escaping @Sendable (String) -> Bool = { _ in false },
            interceptor: (any TrafficInterceptor)? = nil
        ) {
            self.authority = authority
            self.shouldDecode = shouldDecode
            self.interceptor = interceptor
        }
    }

    /// - Parameter upstreamTrustRoots: roots used to verify real servers. Tests pass their own; the app keeps the system's.
    public init(
        port: Int = ProxyServer.defaultPort,
        upstreamTrustRoots: NIOSSLTrustRoots = .default,
        resolvesClients: Bool = false,
        sink: @escaping EventSink
    ) {
        self.clientResolver = resolvesClients ? ClientResolver() : nil
        self.port = port
        self.sink = sink
        self.upstreamTrustRoots = upstreamTrustRoots
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    }

    public func setInterception(_ value: Interception) {
        interception.withLock { $0 = value }
    }

    public func updateInterception(_ change: (inout Interception) -> Void) {
        interception.withLock { change(&$0) }
    }

    /// Finds the process behind a connection (off the event loop). Nil when resolution is off.
    func resolveClient(sourcePort: Int, completion: @escaping @Sendable (Client?) -> Void) {
        guard let clientResolver, let proxyPort = boundPort else { return }
        clientResolver.resolve(sourcePort: sourcePort, proxyPort: proxyPort, completion: completion)
    }

    /// The CA to decode `host` with, or nil to tunnel it.
    func decodingAuthority(for host: String) -> CertificateAuthority? {
        interception.withLock { value in
            guard let authority = value.authority, value.shouldDecode(host) else { return nil }
            return authority
        }
    }

    var interceptor: (any TrafficInterceptor)? {
        interception.withLock { $0.interceptor }
    }

    /// TLS client context for real servers: full certificate verification, never relaxed.
    func upstreamTLSContext() throws -> NIOSSLContext {
        try upstreamTLS.withLock { cached in
            if let cached { return cached }
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.trustRoots = upstreamTrustRoots
            configuration.certificateVerification = .fullVerification
            configuration.applicationProtocols = ["http/1.1"]
            let context = try NIOSSLContext(configuration: configuration)
            cached = context
            return context
        }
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
