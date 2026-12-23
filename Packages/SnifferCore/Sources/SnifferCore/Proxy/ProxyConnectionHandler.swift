import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS

/// Handles one client connection to the proxy.
///
/// Plain HTTP: reads the request, lets rules decide (answer, change, or pass), sends it upstream on a fresh
/// connection, streams the response back (with back-pressure) and records both. One request at a time per
/// connection; pipelined requests wait.
///
/// CONNECT to a decoded host: answers `200`, terminates TLS with a leaf certificate from Sniffer's CA and
/// installs a second instance of this handler (`tlsOrigin` set) that treats the requests inside like plain
/// ones, sending them upstream over verified TLS.
///
/// CONNECT to any other host: opens a TCP connection to the target, answers `200`, then swaps the HTTP
/// handlers for a byte glue.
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
        /// HEAD, 204, 304: the response is sent without a body whatever its headers say.
        var suppressResponseBody = false
        /// Rules whose response hook runs before the client sees the response.
        var responseHooks: [String] = []
        var interceptor: (any TrafficInterceptor)?
        /// The request as rules last saw it (input for response hooks).
        var interceptedRequest: InterceptedRequest?
        /// Response held back while hooks are pending.
        var bufferedHead: HTTPResponseHead?
        var bufferedBody: ByteBuffer?
    }

    private enum State {
        case idle
        case readingRequest(Pending)
        /// The request is complete; rules are deciding what to do with it.
        case intercepting(Pending)
        case forwarding(Pending)
        /// CONNECT received; the decode decision waits for the client to be resolved (bounded).
        case awaitingClient(HTTPRequestHead, ProxyTarget)
        /// CONNECT received; waiting for the upstream TCP connection.
        case connecting(Exchange)
        /// HTTP handlers are being swapped for the glue or for TLS.
        case tunnelReady
        case closed
    }

    private let server: ProxyServer
    /// Set when this handler serves requests inside a decoded CONNECT tunnel.
    private let tlsOrigin: ProxyTarget?
    private var state = State.idle
    private var context: ChannelHandlerContext?
    private var upstream: Channel?
    private var responseHeadSent = false
    private var pendingRead = false
    /// The upstream channel stopped reading because the client could not take more bytes.
    private var upstreamWaitingForClient = false
    /// Request parts that arrived while a response was still streaming.
    private var queuedParts: [HTTPServerRequestPart] = []
    /// Bytes that arrived after CONNECT but before the glue or TLS was in place.
    private var bufferedTunnelReads: [NIOAny] = []
    private var client: Client?
    /// Client resolution was started and has not answered yet.
    private var clientPending = false
    /// The blind tunnel's recorder, kept so a client found later still reaches its row.
    private var tunnelRecorder: TunnelRecorder?
    /// Fires when a CONNECT has waited `clientWaitLimit` for its client.
    private var clientWaitTimer: Scheduled<Void>?
    /// The CONNECT's `.end` part already arrived (while waiting for the client).
    private var connectEndSeen = false
    private var tlsHandshakeDone = false
    private var tlsFailureRecorded = false
    /// Decoding starts while the decoder is still mid-message: the CONNECT's `.end` part follows the head.
    private var expectingConnectEnd = false

    private init(server: ProxyServer, tlsOrigin: ProxyTarget? = nil, client: Client? = nil) {
        self.server = server
        self.tlsOrigin = tlsOrigin
        self.client = client
    }

    static func install(on channel: Channel, server: ProxyServer) throws {
        let sync = channel.pipeline.syncOperations
        try sync.addHandler(makeEncoder(), name: Name.encoder)
        try sync.addHandler(ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), name: Name.decoder)
        try sync.addHandler(ProxyConnectionHandler(server: server))
    }

    /// Framing is done by hand (see `clientResponseHead`): a standalone encoder can't know a response
    /// answers HEAD, and its automatic framing would add a chunked terminator to such a response.
    private static func makeEncoder() -> HTTPResponseEncoder {
        var configuration = HTTPResponseEncoder.Configuration()
        configuration.automaticallySetFramingHeaders = false
        return HTTPResponseEncoder(configuration: configuration)
    }

    private var isBusy: Bool {
        switch state {
        case .intercepting, .forwarding: true
        default: false
        }
    }
}

// MARK: - Client side

extension ProxyConnectionHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if client == nil, let port = context.channel.remoteAddress?.port {
            let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
            let loop = context.eventLoop
            clientPending = server.resolveClient(sourcePort: port) { client in
                loop.execute { owner.value.clientResolved(client) }
            }
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        // Hand any early tunnel bytes to the handler that now follows us (glue or TLS).
        let buffered = bufferedTunnelReads
        bufferedTunnelReads = []
        for data in buffered {
            context.fireChannelRead(data)
        }
        if !buffered.isEmpty {
            context.fireChannelReadComplete()
        }
        self.context = nil
        clientWaitTimer?.cancel()
        clientWaitTimer = nil
    }

    private func clientResolved(_ client: Client?) {
        clientPending = false
        if let client { self.client = client }
        if case .awaitingClient(let head, let target) = state {
            clientWaitTimer?.cancel()
            clientWaitTimer = nil
            decideTunnel(head, target: target)
            return
        }
        guard let client else { return }
        switch state {
        case .readingRequest(var pending):
            pending.exchange.client = client
            state = .readingRequest(pending)
        case .intercepting(var pending):
            pending.exchange.client = client
            state = .intercepting(pending)
        case .forwarding(var pending):
            pending.exchange.client = client
            state = .forwarding(pending)
        case .connecting(var exchange):
            // E.g. the client came after the CONNECT stopped waiting: still show which app it was.
            exchange.client = client
            state = .connecting(exchange)
            server.emit(exchange)
        case .tunnelReady:
            // A blind tunnel already running: the lookup finished after the CONNECT was answered.
            tunnelRecorder?.setClient(client)
        default:
            break
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch state {
        case .awaitingClient:
            // Still HTTP-decoded here; the only part expected is the CONNECT's `.end`.
            if case .end = unwrapInboundIn(data) { connectEndSeen = true }
            return
        case .connecting:
            // Still HTTP-decoded here; the only part expected is the CONNECT's `.end`.
            return
        case .tunnelReady:
            if expectingConnectEnd {
                expectingConnectEnd = false
                return
            }
            // The decoder is gone: these are raw bytes for the glue or TLS.
            bufferedTunnelReads.append(data)
            return
        case .closed:
            return
        case .forwarding, .intercepting:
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
                close(context, reason: "Request arrived before the previous response finished")
                return
            }
            if head.method == .CONNECT {
                if tlsOrigin != nil {
                    respondError(.badRequest, message: "CONNECT inside a decoded tunnel is not supported.", context: context)
                } else {
                    startTunnel(head, context: context)
                }
            } else {
                startRequest(head, context: context)
            }

        case .body(var buffer):
            guard case .readingRequest(var pending) = state else { return }
            // Drop the state's reference while appending, or every chunk copies the whole body so far.
            state = .idle
            pending.exchange.requestBody.append(buffer.readableBytesView)
            if pending.exchange.requestBody.totalSize > server.limits.forwardedRequestBody {
                respondError(.payloadTooLarge, message: "Sniffer forwards request bodies up to \(server.limits.forwardedRequestBody / 1024 / 1024) MB.", context: context)
                return
            }
            if pending.body == nil {
                pending.body = buffer
            } else {
                pending.body!.writeBuffer(&buffer)
            }
            state = .readingRequest(pending)

        case .end:
            guard case .readingRequest(var pending) = state else { return }
            if let interceptor = server.interceptor,
               interceptor.mightIntercept(method: pending.head.method.rawValue, url: pending.target.url) {
                pending.interceptor = interceptor
                // Rules read and rewrite bodies as text: ask the server for an uncompressed response.
                if pending.head.headers.contains(name: "Accept-Encoding") {
                    pending.head.headers.replaceOrAdd(name: "Accept-Encoding", value: "identity")
                }
                state = .intercepting(pending)
                server.emit(pending.exchange)
                intercept(pending, interceptor: interceptor, context: context)
            } else {
                state = .forwarding(pending)
                server.emit(pending.exchange)
                forward(pending, context: context)
            }
        }
    }

    func read(context: ChannelHandlerContext) {
        // Back-pressure: don't read the next request while one is in flight.
        if isBusy {
            pendingRead = true
        } else {
            context.read()
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable, upstreamWaitingForClient {
            upstreamWaitingForClient = false
            upstream?.read()
        }
        context.fireChannelWritabilityChanged()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            tlsHandshakeDone = true
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        switch state {
        case .forwarding(var pending), .intercepting(var pending):
            pending.exchange.state = .failed("Client closed the connection")
            finish(pending.exchange)
        case .connecting(var exchange):
            exchange.state = .failed("Client closed before the tunnel was established")
            finish(exchange)
        case .awaitingClient(let head, let target):
            var exchange = tunnelExchange(target, head: head)
            exchange.state = .failed("Client closed before the tunnel was established")
            finish(exchange)
        default:
            if tlsOrigin != nil, !tlsHandshakeDone {
                recordTLSFailure("The client closed the connection during the TLS handshake. It may not trust Sniffer's root certificate.")
            }
        }
        state = .closed
        clientWaitTimer?.cancel()
        clientWaitTimer = nil
        upstream?.close(promise: nil)
        upstream = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if tlsOrigin != nil, !tlsHandshakeDone {
            recordTLSFailure(Self.describeHandshakeFailure(error))
            state = .closed
            context.close(promise: nil)
            return
        }
        switch state {
        case .idle, .readingRequest:
            if error is NIOSSLError {
                // E.g. the client closed without close_notify between requests.
                state = .closed
                context.close(promise: nil)
            } else {
                respondError(.badRequest, message: "Bad request: \(error)", context: context)
            }
        default:
            close(context, reason: String(describing: error))
        }
    }

    private func startRequest(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        let parsed: ProxyTarget?
        if let origin = tlsOrigin {
            // Inside a tunnel the connection decides where requests go; the URI only gives the path.
            if head.uri.hasPrefix("/") || head.uri == "*" {
                parsed = ProxyTarget(scheme: .https, host: origin.host, port: origin.port, path: head.uri)
            } else if let absolute = ProxyTarget(absoluteURI: head.uri, allowed: [.https]) {
                parsed = ProxyTarget(scheme: .https, host: origin.host, port: origin.port, path: absolute.path)
            } else {
                parsed = nil
            }
        } else {
            parsed = ProxyTarget(absoluteURI: head.uri)
        }
        guard let target = parsed else {
            respondError(.badRequest, message: "Sniffer is a proxy: send requests with an absolute http:// URL.", context: context)
            return
        }
        if tlsOrigin == nil, isSelf(target) {
            respondError(.loopDetected, message: "Refusing to proxy a request to Sniffer itself.", context: context)
            return
        }
        var exchange = Exchange(
            id: server.nextID(),
            kind: .http,
            startedAt: Date(),
            method: head.method.rawValue,
            url: target.url,
            host: target.host,
            port: target.port
        )
        exchange.requestHeaders = head.headers.map { Header(name: $0.name, value: $0.value) }
        exchange.requestBody = Body(limit: server.limits.capturedBody)
        exchange.responseBody = Body(limit: server.limits.capturedBody)
        exchange.client = client
        state = .readingRequest(Pending(
            head: head,
            target: target,
            body: nil,
            exchange: exchange,
            keepAlive: head.isKeepAlive
        ))

        // The whole body is read before going upstream, so answer `Expect: 100-continue` ourselves
        // instead of letting the client wait for its timeout.
        if head.headers[canonicalForm: "expect"].contains(where: { $0.lowercased() == "100-continue" }) {
            context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: .continue))), promise: nil)
        }
    }

    /// True when the target is this proxy's own listener (a request loop).
    private func isSelf(_ target: ProxyTarget) -> Bool {
        guard let port = server.boundPort, target.port == port else { return false }
        return ["127.0.0.1", "localhost", "::1", "0.0.0.0"].contains(target.host)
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
        switch state {
        case .forwarding(var pending), .intercepting(var pending):
            pending.exchange.state = .failed(reason)
            finish(pending.exchange)
        case .connecting(var exchange):
            exchange.state = .failed(reason)
            finish(exchange)
        case .awaitingClient(let head, let target):
            var exchange = tunnelExchange(target, head: head)
            exchange.state = .failed(reason)
            finish(exchange)
        default:
            break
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

    /// Ends the current exchange on the client side and moves on to queued requests.
    private func completeResponse(keepAlive: Bool, context: ChannelHandlerContext) {
        upstream?.close(promise: nil)
        upstream = nil
        upstreamWaitingForClient = false
        responseHeadSent = false
        state = .idle
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            if !keepAlive { channel.close(promise: nil) }
        }
        guard keepAlive else {
            state = .closed
            return
        }
        let queued = queuedParts
        queuedParts = []
        for (index, part) in queued.enumerated() {
            if isBusy {
                queuedParts.append(contentsOf: queued[index...])
                break
            }
            handle(part, context: context)
        }
        if pendingRead, !isBusy {
            pendingRead = false
            context.read()
        }
    }
}

// MARK: - Rules

extension ProxyConnectionHandler {
    private func intercept(_ pending: Pending, interceptor: any TrafficInterceptor, context: ChannelHandlerContext) {
        let request = InterceptedRequest(
            method: pending.head.method.rawValue,
            url: pending.target.url,
            headers: pending.head.headers.map { Header(name: $0.name, value: $0.value) },
            body: pending.body.map { Data($0.readableBytesView) } ?? Data()
        )
        let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
        let loop = context.eventLoop
        Task {
            let decision = await interceptor.interceptRequest(request)
            loop.execute { owner.value.apply(decision, original: request) }
        }
    }

    private func apply(_ decision: RequestDecision, original: InterceptedRequest) {
        guard case .intercepting(var pending) = state, let context else { return }
        switch decision {
        case .respond(let response, let applied):
            pending.exchange.appliedRules = applied
            state = .forwarding(pending)
            sendRuleResponse(response, pending: pending, context: context)

        case .drop(let applied):
            pending.exchange.appliedRules = applied
            state = .intercepting(pending)
            close(context, reason: "Blocked by a rule: connection dropped")

        case .forward(let request, let hooks, let applied):
            pending.exchange.appliedRules = applied
            if request != original {
                guard applyChanges(request, to: &pending) else {
                    state = .forwarding(pending)
                    upstreamFailed("A rule produced an invalid request URL: \(request.url)")
                    return
                }
            }
            pending.responseHooks = hooks
            pending.interceptedRequest = request
            state = .forwarding(pending)
            forward(pending, context: context)
        }
    }

    /// Copies a rule's changes into the pending request. False when the new URL can't be used.
    private func applyChanges(_ request: InterceptedRequest, to pending: inout Pending) -> Bool {
        if request.url != pending.target.url {
            guard let target = ProxyTarget(absoluteURI: request.url, allowed: [.http, .https]), !isSelf(target) else { return false }
            pending.target = target
            pending.exchange.url = target.url
            pending.exchange.host = target.host
            pending.exchange.port = target.port
        }
        pending.head.method = HTTPMethod(rawValue: request.method.uppercased())
        pending.head.headers = HTTPHeaders(request.headers.map { ($0.name, $0.value) })
        var body = ByteBuffer()
        body.writeBytes(request.body)
        pending.body = body
        pending.exchange.method = pending.head.method.rawValue
        pending.exchange.requestHeaders = request.headers
        var captured = Body(limit: server.limits.capturedBody)
        captured.append(request.body)
        pending.exchange.requestBody = captured
        return true
    }

    static func isValidHeader(name: String, value: String) -> Bool {
        let tokenBytes = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
        // Bytes: Character comparison treats look-alikes (KELVIN SIGN == "K") as equal.
        return !name.isEmpty && name.utf8.allSatisfy { tokenBytes.contains($0) }
            // Scalars, not Characters: "\r\n" is a single Character equal to neither "\r" nor "\n".
            && !value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" })
    }

    /// Sends a response made by a rule (Map Local, a script, or a rewritten real response).
    private func sendRuleResponse(_ response: InterceptedResponse, pending: Pending, context: ChannelHandlerContext) {
        var pending = pending
        var headers = HTTPHeaders(response.headers.map { ($0.name, $0.value) })
        Self.removeHopByHop(&headers)
        headers.remove(name: "content-length")
        headers.remove(name: "transfer-encoding")
        // A rule can't send an informational (1xx) or out-of-range status: the client would wait forever.
        let status = (200...599).contains(response.status) ? response.status : 502
        let bodyless = pending.head.method == .HEAD || status == 204 || status == 304
        // Header names/values with control characters would make the encoder fail the connection.
        headers = HTTPHeaders(headers.filter { Self.isValidHeader(name: $0.name, value: $0.value) }.map { ($0.name, $0.value) })
        if !bodyless {
            headers.add(name: "content-length", value: String(response.body.count))
        }
        if !pending.keepAlive {
            headers.add(name: "connection", value: "close")
        }
        pending.exchange.statusCode = status
        pending.exchange.responseHeaders = headers.map { Header(name: $0.name, value: $0.value) }
        var captured = Body(limit: server.limits.capturedBody)
        captured.append(response.body)
        pending.exchange.responseBody = captured
        pending.exchange.state = .completed

        context.write(wrapOutboundOut(.head(HTTPResponseHead(
            version: pending.head.version,
            status: HTTPResponseStatus(statusCode: status),
            headers: headers
        ))), promise: nil)
        if !bodyless, !response.body.isEmpty {
            var buffer = context.channel.allocator.buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        finish(pending.exchange)
        completeResponse(keepAlive: pending.keepAlive, context: context)
    }

    private func runResponseHooks(_ pending: Pending, head: HTTPResponseHead, context: ChannelHandlerContext) {
        guard let interceptor = pending.interceptor, let request = pending.interceptedRequest else { return }
        let response = InterceptedResponse(
            status: Int(head.status.code),
            headers: head.headers.map { Header(name: $0.name, value: $0.value) },
            body: pending.bufferedBody.map { Data($0.readableBytesView) } ?? Data()
        )
        let hooks = pending.responseHooks
        let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
        let loop = context.eventLoop
        Task {
            let (rewritten, applied) = await interceptor.interceptResponse(request, response, hooks: hooks)
            loop.execute { owner.value.responseHooksDone(rewritten, applied: applied) }
        }
    }

    private func responseHooksDone(_ response: InterceptedResponse, applied: [String]) {
        guard case .forwarding(var pending) = state, let context else { return }
        for name in applied where !pending.exchange.appliedRules.contains(name) {
            pending.exchange.appliedRules.append(name)
        }
        sendRuleResponse(response, pending: pending, context: context)
    }
}

// MARK: - Upstream

extension ProxyConnectionHandler {
    /// Headers that only make sense for one connection (RFC 9110 §7.6.1). `upgrade` is dropped too:
    /// protocol switches (WebSocket) are not supported yet, so the request goes on as plain HTTP.
    private static let hopByHopHeaders = [
        "connection", "keep-alive", "proxy-connection", "proxy-authorization", "proxy-authenticate",
        "te", "trailer", "upgrade",
    ]

    private static func removeHopByHop(_ headers: inout HTTPHeaders) {
        let listed = headers[canonicalForm: "connection"].map { $0.lowercased() }
        for name in hopByHopHeaders + listed {
            headers.remove(name: name)
        }
    }

    private func forward(_ pending: Pending, context: ChannelHandlerContext) {
        var headers = pending.head.headers
        Self.removeHopByHop(&headers)
        headers.remove(name: "expect")
        headers.replaceOrAdd(name: "connection", value: "close")
        // RFC 9112 §3.2.2: a proxy replaces Host with the authority of the request target.
        headers.replaceOrAdd(name: "host", value: pending.target.hostHeader)
        // The body is sent in one piece, so frame it with a length (rules may have changed it).
        let hadBodyFraming = headers.contains(name: "content-length") || headers.contains(name: "transfer-encoding")
        headers.remove(name: "content-length")
        headers.remove(name: "transfer-encoding")
        let bodyLength = pending.body?.readableBytes ?? 0
        if bodyLength > 0 || hadBodyFraming {
            headers.add(name: "content-length", value: String(bodyLength))
        }
        let requestHead = HTTPRequestHead(
            version: .http1_1,
            method: pending.head.method,
            uri: pending.target.path,
            headers: headers
        )

        let tls: NIOSSLContext?
        if pending.target.scheme == .https {
            do {
                tls = try server.upstreamTLSContext()
            } catch {
                upstreamFailed("TLS setup failed: \(error)")
                return
            }
        } else {
            tls = nil
        }
        let host = pending.target.host
        let serverName = Self.isIPAddress(host) ? nil : host

        let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
        let body = pending.body
        ClientBootstrap(group: context.eventLoop)
            .channelOption(.socketOption(.tcp_nodelay), value: 1)
            .channelOption(.autoRead, value: false)
            .connectTimeout(.seconds(15))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let sync = channel.pipeline.syncOperations
                    if let tls {
                        try sync.addHandler(try NIOSSLClientHandler(context: tls, serverHostname: serverName))
                    }
                    try sync.addHTTPClientHandlers()
                    try sync.addHandler(UpstreamHTTPHandler(owner: owner, head: requestHead, body: body))
                }
            }
            .connect(host: host, port: pending.target.port)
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
                    handler.upstreamFailed("Could not connect to \(host):\(pending.target.port): \(error)")
                }
            }
    }

    static func isIPAddress(_ host: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }

    /// Whether the client can take more response bytes right now.
    fileprivate var clientWritable: Bool {
        context?.channel.isWritable ?? false
    }

    fileprivate func upstreamPausedForClient() {
        upstreamWaitingForClient = true
    }

    fileprivate func upstreamPart(_ part: HTTPClientResponsePart) {
        guard case .forwarding(var pending) = state, let context else { return }
        let holdForHooks = !pending.responseHooks.isEmpty
        switch part {
        case .head(let head):
            // Informational responses (100 Continue) are not forwarded: the full body was already sent.
            if (100..<200).contains(head.status.code) { return }
            pending.exchange.statusCode = Int(head.status.code)
            pending.exchange.responseHeaders = head.headers.map { Header(name: $0.name, value: $0.value) }
            if holdForHooks {
                pending.bufferedHead = head
                state = .forwarding(pending)
                return
            }
            let clientHead = clientResponseHead(for: head, pending: &pending)
            // Flush now: SSE and long-poll origins send headers and then wait.
            context.writeAndFlush(wrapOutboundOut(.head(clientHead)), promise: nil)
            responseHeadSent = true
            state = .forwarding(pending)

        case .body(var buffer):
            // Drop the state's reference while appending, or every chunk copies the whole body so far.
            state = .idle
            pending.exchange.responseBody.append(buffer.readableBytesView)
            pending.exchange.bytesDown += buffer.readableBytes
            if holdForHooks {
                if pending.bufferedBody == nil {
                    pending.bufferedBody = buffer
                } else {
                    pending.bufferedBody!.writeBuffer(&buffer)
                }
                state = .forwarding(pending)
                if pending.bufferedBody!.readableBytes > server.limits.bufferedResponseBody {
                    upstreamFailed("The response is too large for rule scripts (over \(server.limits.bufferedResponseBody / 1024 / 1024) MB)")
                }
                return
            }
            state = .forwarding(pending)
            if !pending.suppressResponseBody {
                context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            }

        case .end:
            upstream?.close(promise: nil)
            upstream = nil
            if holdForHooks, let head = pending.bufferedHead {
                runResponseHooks(pending, head: head, context: context)
                return
            }
            pending.exchange.state = .completed
            finish(pending.exchange)
            completeResponse(keepAlive: pending.keepAlive, context: context)
        }
    }

    /// Re-frames the upstream response for the client connection, which may stay open.
    /// The encoder adds no framing headers, so this decides them all.
    private func clientResponseHead(for head: HTTPResponseHead, pending: inout Pending) -> HTTPResponseHead {
        var headers = head.headers
        Self.removeHopByHop(&headers)

        let clientIsHTTP11 = pending.head.version.major > 1 || (pending.head.version.major == 1 && pending.head.version.minor >= 1)
        let bodyless = pending.head.method == .HEAD || head.status == .noContent || head.status == .notModified
        let hasLength = headers.contains(name: "content-length")

        if bodyless {
            // No body follows. Keep Content-Length as advertised (allowed for HEAD/304) but never
            // claim chunked, or the encoder would write a chunk terminator.
            pending.suppressResponseBody = true
            headers.remove(name: "transfer-encoding")
        } else if hasLength {
            headers.remove(name: "transfer-encoding")
        } else if clientIsHTTP11 {
            // The decoder already removed any upstream chunking; re-chunk for the client. NIO's encoder
            // only recognises the exact value "chunked" (not "Chunked" or "gzip, chunked").
            headers.replaceOrAdd(name: "transfer-encoding", value: "chunked")
        } else {
            // HTTP/1.0 can't do chunked: the end of the body is the end of the connection.
            headers.remove(name: "transfer-encoding")
            pending.keepAlive = false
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
/// Reads one batch at a time, and only while the client can take more (back-pressure).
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
        context.read()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        if case .end = part { sawEnd = true }
        owner.value.upstreamPart(part)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        guard !sawEnd else { return }
        if owner.value.clientWritable {
            context.read()
        } else {
            owner.value.upstreamPausedForClient()
        }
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

// MARK: - CONNECT

extension ProxyConnectionHandler {
    private func startTunnel(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard let target = ProxyTarget(connectAuthority: head.uri) else {
            respondError(.badRequest, message: "CONNECT needs host:port", context: context)
            return
        }
        if isSelf(target) {
            respondError(.loopDetected, message: "Refusing to tunnel to Sniffer itself.", context: context)
            return
        }
        // Decoding by app needs the client. Resolution runs off the event loop; wait for it (bounded by a
        // timer on the loop, nothing blocks), then decide. Without it the decision is host-only.
        if clientPending, client == nil, let limit = server.clientWait(for: target.host) {
            state = .awaitingClient(head, target)
            let owner = NIOLoopBound(self, eventLoop: context.eventLoop)
            clientWaitTimer = context.eventLoop.scheduleTask(in: limit) {
                owner.value.clientWaitExpired()
            }
            return
        }
        decideTunnel(head, target: target)
    }

    private func clientWaitExpired() {
        clientWaitTimer = nil
        guard case .awaitingClient(let head, let target) = state else { return }
        decideTunnel(head, target: target)
    }

    /// Decodes or tunnels with whatever client is known now.
    private func decideTunnel(_ head: HTTPRequestHead, target: ProxyTarget) {
        guard let context else { return }
        if let authority = server.decodingAuthority(for: target.host, client: client),
           let tlsContext = try? authority.serverContext(for: target.host) {
            startDecoding(target, tlsContext: tlsContext, context: context)
        } else {
            startBlindTunnel(target, head: head, context: context)
        }
    }

    /// Terminates the client's TLS here and serves the requests inside with a fresh handler.
    private func startDecoding(_ target: ProxyTarget, tlsContext: NIOSSLContext, context: ChannelHandlerContext) {
        state = .tunnelReady
        // After waiting for the client the `.end` has already been read; don't swallow the ClientHello instead.
        expectingConnectEnd = !connectEndSeen
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)

        let origin = ProxyTarget(scheme: .https, host: target.host, port: target.port, path: "/")
        do {
            let pipeline = context.pipeline.syncOperations
            _ = pipeline.removeHandler(name: Name.encoder)
            try pipeline.addHandlers(
                [
                    NIOSSLServerHandler(context: tlsContext),
                    Self.makeEncoder(),
                    ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .dropBytes)),
                    ProxyConnectionHandler(server: server, tlsOrigin: origin, client: client),
                ],
                position: .after(self)
            )
            // The decoder is mid-message: it still emits the CONNECT's `.end` (swallowed here), then forwards
            // bytes it already read (the ClientHello). Leave only after it is gone, so none of that reaches TLS
            // as an HTTP part; handlerRemoved passes the bytes on and the read-complete makes TLS process them.
            let channel = context.channel
            let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
            pipeline.removeHandler(name: Name.decoder).whenSuccess {
                let context = bound.value
                context.pipeline.syncOperations.removeHandler(context: context).whenSuccess {
                    channel.pipeline.fireChannelReadComplete()
                }
            }
        } catch {
            close(context, reason: "TLS setup failed: \(error)")
        }
    }

    private func recordTLSFailure(_ reason: String) {
        guard let origin = tlsOrigin, !tlsFailureRecorded else { return }
        tlsFailureRecorded = true
        var exchange = Exchange(
            id: server.nextID(),
            kind: .tunnel,
            startedAt: Date(),
            method: "CONNECT",
            url: "https://\(origin.hostHeader)",
            host: origin.host,
            port: origin.port
        )
        exchange.client = client
        exchange.state = .failed(reason)
        finish(exchange)
    }

    static func describeHandshakeFailure(_ error: Error) -> String {
        let text = String(describing: error).uppercased()
        if text.contains("UNKNOWN_CA") || text.contains("CERTIFICATE_UNKNOWN") || text.contains("BAD_CERTIFICATE") {
            return "The client rejected Sniffer's certificate: it doesn't trust the Sniffer root CA, or the app pins its certificates."
        }
        return "TLS handshake with the client failed: \(error)"
    }

    private func tunnelExchange(_ target: ProxyTarget, head: HTTPRequestHead) -> Exchange {
        var exchange = Exchange(
            id: server.nextID(),
            kind: .tunnel,
            startedAt: Date(),
            method: "CONNECT",
            url: target.port == 443 ? "https://\(target.host)" : "https://\(target.host):\(target.port)",
            host: target.host,
            port: target.port
        )
        exchange.requestHeaders = head.headers.map { Header(name: $0.name, value: $0.value) }
        exchange.client = client
        return exchange
    }

    private func startBlindTunnel(_ target: ProxyTarget, head: HTTPRequestHead, context: ChannelHandlerContext) {
        let exchange = tunnelExchange(target, head: head)
        state = .connecting(exchange)
        server.emit(exchange)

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
                    handler.tunnelConnected(peer)
                case .failure(let error):
                    // The state's copy may have gained the client since the tunnel started.
                    guard case .connecting(var failed) = handler.state else { return }
                    failed.state = .failed("Could not connect: \(error)")
                    handler.finish(failed)
                    if let context = handler.context {
                        handler.respondError(.badGateway, message: "Could not connect to \(target.host):\(target.port)", context: context)
                    }
                }
            }
    }

    private func tunnelConnected(_ peer: Channel) {
        guard case .connecting(let exchange) = state, let context else {
            // The client left first; `channelInactive` already finished the exchange.
            peer.close(promise: nil)
            return
        }
        state = .tunnelReady

        // RFC 9110 §9.3.6: a 2xx to CONNECT carries no Content-Length or Transfer-Encoding.
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)

        do {
            let pipeline = context.pipeline.syncOperations
            _ = context.channel.setOption(.allowRemoteHalfClosure, value: true)
            _ = pipeline.removeHandler(name: Name.encoder)

            let recorder = TunnelRecorder(exchange: exchange, sink: server.eventSink)
            tunnelRecorder = recorder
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
