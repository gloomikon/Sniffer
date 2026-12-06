import Foundation
import NIOCore

/// Shared state of one CONNECT tunnel. Both glue handlers live on the same event loop, so no locking.
final class TunnelRecorder {
    private var exchange: Exchange
    private let sink: ProxyServer.EventSink
    private var finished = false

    init(exchange: Exchange, sink: @escaping ProxyServer.EventSink) {
        self.exchange = exchange
        self.sink = sink
    }

    /// The client app was found after the tunnel opened: show it on the tunnel's row now.
    func setClient(_ client: Client) {
        guard !finished, exchange.client == nil else { return }
        exchange.client = client
        sink(exchange)
    }

    func countUp(_ bytes: Int) { exchange.bytesUp += bytes }
    func countDown(_ bytes: Int) { exchange.bytesDown += bytes }

    func finish(error: String? = nil) {
        guard !finished else { return }
        finished = true
        exchange.state = error.map { .failed($0) } ?? .completed
        exchange.duration = Date().timeIntervalSince(exchange.startedAt)
        sink(exchange)
    }
}

/// Copies bytes between two channels in both directions, with back-pressure and half-close.
/// Shape follows the GlueHandler from swift-nio's connect-proxy example.
final class GlueHandler {
    enum Side { case client, server }

    private var partner: GlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false
    private let side: Side
    private let recorder: TunnelRecorder

    private init(side: Side, recorder: TunnelRecorder) {
        self.side = side
        self.recorder = recorder
    }

    static func matchedPair(recorder: TunnelRecorder) -> (client: GlueHandler, server: GlueHandler) {
        let client = GlueHandler(side: .client, recorder: recorder)
        let server = GlueHandler(side: .server, recorder: recorder)
        client.partner = server
        server.partner = client
        return (client, server)
    }

    private func partnerWrite(_ buffer: ByteBuffer) {
        context?.write(wrapOutboundOut(buffer), promise: nil)
    }

    private func partnerFlush() {
        context?.flush()
    }

    private func partnerWriteEOF() {
        context?.close(mode: .output, promise: nil)
    }

    private func partnerCloseFull() {
        context?.close(promise: nil)
    }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool {
        context?.channel.isWritable ?? false
    }
}

extension GlueHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        self.partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        switch side {
        case .client: recorder.countUp(buffer.readableBytes)
        case .server: recorder.countDown(buffer.readableBytes)
        }
        partner?.partnerWrite(buffer)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        recorder.finish()
        partner?.partnerCloseFull()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerWriteEOF()
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        recorder.finish(error: String(describing: error))
        partner?.partnerCloseFull()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
