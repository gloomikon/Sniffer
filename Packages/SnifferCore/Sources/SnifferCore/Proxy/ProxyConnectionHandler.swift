import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// Handles one client connection to the proxy.
///
/// Plain HTTP: reads the whole request, sends it upstream on a fresh connection, streams the response back
/// and records both. One request at a time per connection: reading pauses until the response is done.
///
/// CONNECT: opens a TCP connection to the target, answers `200`, then swaps the HTTP handlers for a byte glue.
final class ProxyConnectionHandler {
    private enum Name {
        static let encoder = "sniffer.http.encoder"
        static let decoder = "sniffer.http.decoder"
    }

    private struct Pending {
        var head: HTTPRequestHead
        var target: ProxyTarget
        var body: ByteBuffer?
        var exchange: Exchange
        var keepAlive: Bool
    }

    private enum State {
        case idle
        case readingRequest(Pending)
        case forwarding(Pending)
        /// CONNECT received; waiting for the upstream TCP connection.
        case connecting
        /// Upstream connected; HTTP handlers are being swapped for the glue.
        case tunnelReady
        case closed
    }

    private let server: ProxyServer
    private var state = State.idle
    private var context: ChannelHandlerContext?
    private var upstream: Channel?
    private var responseHeadSent = false
    private var pendingRead = false
    /// Request parts that arrived while a response was still streaming.
    private var queuedParts: [HTTPServerRequestPart] = []
    /// Bytes that arrived after CONNECT but before the glue was in place.
    private var bufferedTunnelReads: [NIOAny] = []

    private init(server: ProxyServer) {
        self.server = server
    }

    static func install(on channel: Channel, server: ProxyServer) throws {
        let sync = channel.pipeline.syncOperations
        try sync.addHandler(HTTPResponseEncoder(), name: Name.encoder)
        try sync.addHandler(
            ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
            name: Name.decoder
        )
        try sync.addHandler(ProxyConnectionHandler(server: server))
    }
}

// MARK: - Client side

extension ProxyConnectionHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        // Hand any early tunnel bytes to the glue that now follows us.
        let buffered = bufferedTunnelReads
        bufferedTunnelReads = []
        for data in buffered {
            context.fireChannelRead(data)
        }
        if !buffered.isEmpty {
            context.fireChannelReadComplete()
        }
        self.context = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch state {
        case .connecting:
            // Still HTTP-decoded here; the only part expected is the CONNECT's `.end`.
            return
        case .tunnelReady:
            // The decoder is gone: these are raw bytes for the glue.
            bufferedTunnelReads.append(data)
            return
        case .closed:
            return
        case .forwarding:
            // A pipelined request: keep it until the current response is done.
            queuedParts.append(unwrapInboundIn(data))
            return
        case .idle, .readingRequest:
            break
        }
        handle(unwrapInboundIn(data), context: context)
    }

    private func handle(_ part: HTTPServerRequestPart, context: ChannelHandlerContext) {
        switch part {
        case .head(let head):
            guard case .idle = state else {
                close(context, reason: "request arrived before the previous response finished")
                return
            }
            if head.method == .CONNECT {
                startTunnel(head, context: context)
            } else {
                startRequest(head, context: context)
            }

        case .body(var buffer):
            guard case .readingRequest(var pending) = state else { return }
            pending.exchange.requestBody.append(buffer.readableBytesView)
            if pending.body == nil {
                pending.body = buffer
            } else {
                pending.body!.writeBuffer(&buffer)
            }
            state = .readingRequest(pending)

        case .end:
            guard case .readingRequest(let pending) = state else { return }
            state = .forwarding(pending)
            server.emit(pending.exchange)
            forward(pending, context: context)
        }
    }

    func read(context: ChannelHandlerContext) {
        // Back-pressure: don't read the next request while one is in flight.
        if case .forwarding = state {
            pendingRead = true
        } else {
            context.read()
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if case .forwarding(var pending) = state {
            pending.exchange.state = .failed("Client closed the connection")
            finish(pending.exchange)
        }
        state = .closed
        upstream?.close(promise: nil)
        upstream = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        switch state {
        case .idle, .readingRequest:
            respondError(.badRequest, message: "Bad request: \(error)", context: context)
        default:
            close(context, reason: String(describing: error))
        }
    }

    private func startRequest(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard let target = ProxyTarget(absoluteURI: head.uri) else {
            respondError(.badRequest, message: "Sniffer is a proxy: send requests with an absolute http:// URL.", context: context)
            return
        }
        var exchange = Exchange(
            id: server.nextID(),
            kind: .http,
            startedAt: Date(),
            method: head.method.rawValue,
            url: head.uri,
            host: target.host,
            port: target.port
        )
        exchange.requestHeaders = head.headers.map { Header(name: $0.name, value: $0.value) }
        state = .readingRequest(Pending(
            head: head,
            target: target,
            body: nil,
            exchange: exchange,
            keepAlive: head.isKeepAlive
        ))
    }

    private func respondError(_ status: HTTPResponseStatus, message: String, context: ChannelHandlerContext) {
        state = .closed
        var body = context.channel.allocator.buffer(capacity: message.utf8.count + 1)
        body.writeString(message + "\n")
        var headers = HTTPHeaders()
        headers.add(name: "content-type", value: "text/plain; charset=utf-8")
        headers.add(name: "content-length", value: String(body.readableBytes))
        headers.add(name: "connection", value: "close")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            channel.close(promise: nil)
        }
    }

    private func close(_ context: ChannelHandlerContext, reason: String) {
        if case .forwarding(var pending) = state {
            pending.exchange.state = .failed(reason)
            finish(pending.exchange)
        }
        state = .closed
        upstream?.close(promise: nil)
        upstream = nil
        context.close(promise: nil)
    }

    private func finish(_ exchange: Exchange) {
        var exchange = exchange
        exchange.duration = Date().timeIntervalSince(exchange.startedAt)
        server.emit(exchange)
    }
}

// MARK: - Plain HTTP upstream

extension ProxyConnectionHandler {
    private func forward(_ pending: Pending, context: ChannelHandlerContext) {
        var headers = pending.head.headers
        headers.remove(name: "proxy-connection")
        headers.remove(name: "proxy-authorization")
        headers.remove(name: "keep-alive")
        headers.replaceOrAdd(name: "connection", value: "close")
        if !headers.contains(name: "host") {
            headers.add(name: "host", value: pending.target.hostHeader)
        }
        let requestHead = HTTPRequestHead(
            version: .http1_1,
            method: pending.head.method,
            uri: pending.target.path,
            headers: headers
        )

        let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
        let body = pending.body
        ClientBootstrap(group: context.eventLoop)
            .channelOption(.socketOption(.tcp_nodelay), value: 1)
            .connectTimeout(.seconds(15))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(
                        UpstreamHTTPHandler(owner: owner, head: requestHead, body: body)
                    )
                }
            }
            .connect(host: pending.target.host, port: pending.target.port)
            .whenComplete { result in
                let handler = owner.value
                switch result {
                case .success(let channel):
                    if case .forwarding = handler.state {
                        handler.upstream = channel
                    } else {
                        channel.close(promise: nil)
                    }
                case .failure(let error):
                    handler.upstreamFailed("Could not connect to \(pending.target.host):\(pending.target.port): \(error)")
                }
            }
    }

    fileprivate func upstreamPart(_ part: HTTPClientResponsePart) {
        guard case .forwarding(var pending) = state, let context else { return }
        switch part {
        case .head(let head):
            // Informational responses (100 Continue) are not forwarded: the full body was already sent.
            if (100..<200).contains(head.status.code) { return }
            pending.exchange.statusCode = Int(head.status.code)
            pending.exchange.responseHeaders = head.headers.map { Header(name: $0.name, value: $0.value) }
            context.write(wrapOutboundOut(.head(clientResponseHead(for: head, pending: &pending))), promise: nil)
            responseHeadSent = true
            state = .forwarding(pending)

        case .body(let buffer):
            pending.exchange.responseBody.append(buffer.readableBytesView)
            pending.exchange.bytesDown += buffer.readableBytes
            state = .forwarding(pending)
            context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)

        case .end:
            pending.exchange.state = .completed
            finish(pending.exchange)
            upstream?.close(promise: nil)
            upstream = nil
            responseHeadSent = false
            state = .idle
            let keepAlive = pending.keepAlive
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                if !keepAlive { channel.close(promise: nil) }
            }
            guard keepAlive else { return }
            let queued = queuedParts
            queuedParts = []
            for (index, part) in queued.enumerated() {
                if case .forwarding = state {
                    queuedParts.append(contentsOf: queued[index...])
                    break
                }
                handle(part, context: context)
            }
            if pendingRead, case .forwarding = state {} else if pendingRead {
                pendingRead = false
                context.read()
            }
        }
    }

    /// Re-frames the upstream response for the client connection, which may stay open.
    private func clientResponseHead(for head: HTTPResponseHead, pending: inout Pending) -> HTTPResponseHead {
        var headers = head.headers
        headers.remove(name: "connection")
        headers.remove(name: "keep-alive")
        headers.remove(name: "proxy-connection")

        let bodyless = pending.head.method == .HEAD || head.status == .noContent || head.status == .notModified
        let framed = headers.contains(name: "content-length") || headers.contains(name: "transfer-encoding")
        let clientIsHTTP11 = pending.head.version.major > 1 || (pending.head.version.major == 1 && pending.head.version.minor >= 1)
        if !bodyless, !framed {
            if clientIsHTTP11 {
                headers.add(name: "transfer-encoding", value: "chunked")
            } else {
                // HTTP/1.0 can't do chunked: the end of the body is the end of the connection.
                pending.keepAlive = false
            }
        }
        if !pending.keepAlive {
            headers.add(name: "connection", value: "close")
        }
        return HTTPResponseHead(version: pending.head.version, status: head.status, headers: headers)
    }

    fileprivate func upstreamFailed(_ reason: String) {
        guard case .forwarding = state, let context else { return }
        if responseHeadSent {
            close(context, reason: reason)
        } else {
            if case .forwarding(var pending) = state {
                pending.exchange.state = .failed(reason)
                pending.exchange.statusCode = 502
                finish(pending.exchange)
            }
            upstream?.close(promise: nil)
            upstream = nil
            respondError(.badGateway, message: reason, context: context)
        }
    }
}

/// Sends one request on a fresh upstream connection and passes response parts back to the owner.
private final class UpstreamHTTPHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let owner: NIOLoopBound<ProxyConnectionHandler>
    private let head: HTTPRequestHead
    private let body: ByteBuffer?
    private var sawEnd = false

    init(owner: NIOLoopBound<ProxyConnectionHandler>, head: HTTPRequestHead, body: ByteBuffer?) {
        self.owner = owner
        self.head = head
        self.body = body
    }

    func channelActive(context: ChannelHandlerContext) {
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if let body, body.readableBytes > 0 {
            context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        if case .end = part { sawEnd = true }
        owner.value.upstreamPart(part)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !sawEnd {
            owner.value.upstreamFailed("Server closed the connection before the response ended")
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !sawEnd {
            owner.value.upstreamFailed(String(describing: error))
        }
        context.close(promise: nil)
    }
}

// MARK: - CONNECT tunnel

extension ProxyConnectionHandler {
    private func startTunnel(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard let target = ProxyTarget(connectAuthority: head.uri) else {
            respondError(.badRequest, message: "CONNECT needs host:port", context: context)
            return
        }
        var exchange = Exchange(
            id: server.nextID(),
            kind: .tunnel,
            startedAt: Date(),
            method: "CONNECT",
            url: target.port == 443 ? "https://\(target.hostHeader)" : "https://\(target.host):\(target.port)",
            host: target.host,
            port: target.port
        )
        exchange.requestHeaders = head.headers.map { Header(name: $0.name, value: $0.value) }
        state = .connecting
        server.emit(exchange)
        let started = exchange

        let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
        ClientBootstrap(group: context.eventLoop)
            .channelOption(.socketOption(.tcp_nodelay), value: 1)
            .channelOption(.allowRemoteHalfClosure, value: true)
            .connectTimeout(.seconds(15))
            .connect(host: target.host, port: target.port)
            .whenComplete { result in
                let handler = owner.value
                switch result {
                case .success(let peer):
                    handler.tunnelConnected(peer, exchange: started)
                case .failure(let error):
                    var failed = started
                    failed.state = .failed("Could not connect: \(error)")
                    handler.finish(failed)
                    if let context = handler.context {
                        handler.respondError(.badGateway, message: "Could not connect to \(target.host):\(target.port)", context: context)
                    }
                }
            }
    }

    private func tunnelConnected(_ peer: Channel, exchange: Exchange) {
        guard case .connecting = state, let context else {
            peer.close(promise: nil)
            return
        }
        state = .tunnelReady

        var headers = HTTPHeaders()
        headers.add(name: "content-length", value: "0")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)

        do {
            let pipeline = context.pipeline.syncOperations
            _ = context.channel.setOption(.allowRemoteHalfClosure, value: true)
            _ = pipeline.removeHandler(name: Name.encoder)

            let recorder = TunnelRecorder(exchange: exchange, sink: server.eventSink)
            let glue = GlueHandler.matchedPair(recorder: recorder)
            try pipeline.addHandler(glue.client)
            try peer.pipeline.syncOperations.addHandler(glue.server)

            // Removing the decoder forwards bytes it already read (e.g. a TLS ClientHello sent right behind
            // the CONNECT) without a read-complete, so fire one to make the glue flush them.
            let channel = context.channel
            pipeline.removeHandler(name: Name.decoder).whenSuccess {
                channel.pipeline.fireChannelReadComplete()
            }
            _ = pipeline.removeHandler(context: context)
        } catch {
            var failed = exchange
            failed.state = .failed("Tunnel setup failed: \(error)")
            finish(failed)
            peer.close(promise: nil)
            context.close(promise: nil)
        }
    }
}
