import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization
import Testing
@testable import SnifferCore

/// End-to-end tests: a real proxy on 127.0.0.1, a tiny origin server, and a raw TCP client
/// (raw on purpose: URLSession skips proxies for localhost).
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ProxyServerTests {
    @Test func forwardsGetAndRecordsExchange() async throws {
        try await withHarness { h in
            let response = try await h.send("GET http://127.0.0.1:\(h.originPort)/hello?x=1 HTTP/1.1\r\nHost: 127.0.0.1:\(h.originPort)\r\nConnection: close\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 200 OK"))
            #expect(response.contains("hello GET /hello?x=1"))

            let exchange = try await h.waitForExchange { $0.state == .completed }
            #expect(exchange.kind == .http)
            #expect(exchange.statusCode == 200)
            #expect(exchange.host == "127.0.0.1")
            #expect(String(decoding: exchange.responseBody.data, as: UTF8.self).contains("hello GET"))
        }
    }

    @Test func forwardsRequestBody() async throws {
        try await withHarness { h in
            let response = try await h.send("POST http://127.0.0.1:\(h.originPort)/hello HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nabcde")
            #expect(response.contains("hello POST /hello body=abcde"))
            let exchange = try await h.waitForExchange { $0.state == .completed }
            #expect(exchange.requestBody.data == Data("abcde".utf8))
        }
    }

    @Test func capturesOnlyUpToTheServersLimitButForwardsTheWholeBody() async throws {
        try await withHarness(limits: .init(capturedBody: 1000)) { h in
            let body = String(repeating: "a", count: 300_000) + "z"
            let response = try await h.send("POST http://127.0.0.1:\(h.originPort)/hello HTTP/1.1\r\nHost: x\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
            #expect(response.contains(body))
            let exchange = try await h.waitForExchange { $0.state == .completed }
            #expect(exchange.requestBody.data.count == 1000)
            #expect(exchange.requestBody.totalSize == body.utf8.count)
            #expect(exchange.responseBody.data.count == 1000)
            #expect(exchange.responseBody.isTruncated)
        }
    }

    @Test func refusesRequestBodiesOverTheServersLimit() async throws {
        try await withHarness(limits: .init(forwardedRequestBody: 4)) { h in
            let response = try await h.send("POST http://127.0.0.1:\(h.originPort)/hello HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nabcde")
            #expect(response.hasPrefix("HTTP/1.1 413"))
        }
    }

    @Test func servesPipelinedRequestsInOrder() async throws {
        try await withHarness { h in
            let first = "GET http://127.0.0.1:\(h.originPort)/one HTTP/1.1\r\nHost: x\r\n\r\n"
            let second = "GET http://127.0.0.1:\(h.originPort)/two HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
            let response = try await h.send(first + second)
            let one = try #require(response.range(of: "hello GET /one"))
            let two = try #require(response.range(of: "hello GET /two"))
            #expect(one.lowerBound < two.lowerBound)
        }
    }

    @Test func reframesCloseDelimitedResponsesAsChunked() async throws {
        try await withHarness { h in
            let response = try await h.send("GET http://127.0.0.1:\(h.originPort)/until-close HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            #expect(response.lowercased().contains("transfer-encoding: chunked"))
            #expect(response.contains("streamed body"))
        }
    }

    @Test func rejectsOriginFormRequests() async throws {
        try await withHarness { h in
            let response = try await h.send("GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 400"))
        }
    }

    @Test func answersBadGatewayWhenOriginIsDown() async throws {
        try await withHarness { h in
            let deadPort = try await TestServers.unusedPort()
            let response = try await h.send("GET http://127.0.0.1:\(deadPort)/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 502"))
            let exchange = try await h.waitForExchange { if case .failed = $0.state { true } else { false } }
            #expect(exchange.statusCode == 502)
        }
    }

    @Test func tunnelsConnectIncludingEarlyBytes() async throws {
        try await withHarness { h in
            // "ping" is sent right behind the CONNECT, before the proxy has answered.
            let response = try await h.send("CONNECT 127.0.0.1:\(h.echoPort) HTTP/1.1\r\nHost: 127.0.0.1:\(h.echoPort)\r\n\r\nping")
            #expect(response.hasPrefix("HTTP/1.1 200"))
            #expect(response.hasSuffix("pong:ping"))

            let exchange = try await h.waitForExchange { $0.kind == .tunnel && $0.state == .completed }
            #expect(exchange.method == "CONNECT")
            #expect(exchange.bytesUp == 4)
            #expect(exchange.bytesDown == 9)
        }
    }
    @Test func headResponseDoesNotCorruptNextResponseOnKeepAlive() async throws {
        try await withHarness { h in
            let head = "HEAD http://127.0.0.1:\(h.originPort)/chunked HTTP/1.1\r\nHost: x\r\n\r\n"
            let next = "GET http://127.0.0.1:\(h.originPort)/two HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
            let response = try await h.send(head + next)
            let firstHeadEnd = try #require(response.range(of: "\r\n\r\n"))
            #expect(response[firstHeadEnd.upperBound...].hasPrefix("HTTP/1.1 200"))
            #expect(response.contains("hello GET /two"))
        }
    }

    @Test func http10ClientGetsUnchunkedBodyAndClose() async throws {
        try await withHarness { h in
            let response = try await h.send("GET http://127.0.0.1:\(h.originPort)/chunked HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\n")
            #expect(!response.lowercased().contains("transfer-encoding"))
            #expect(response.lowercased().contains("connection: close"))
            #expect(response.hasSuffix("chunked body"))
        }
    }

    @Test func rechunksMixedCaseChunkedResponses() async throws {
        try await withHarness { h in
            let response = try await h.send("GET http://127.0.0.1:\(h.originPort)/mixed-case-chunked HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            #expect(response.contains("transfer-encoding: chunked"))
            #expect(response.hasSuffix("3\r\nabc\r\n0\r\n\r\n"))
        }
    }

    @Test func noContentResponseHasNoBodyFraming() async throws {
        try await withHarness { h in
            let response = try await h.send("GET http://127.0.0.1:\(h.originPort)/nocontent HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 204"))
            #expect(response.hasSuffix("\r\n\r\n"))
        }
    }

    @Test func replacesHostHeaderWithTargetAuthority() async throws {
        try await withHarness { h in
            let response = try await h.send("GET http://127.0.0.1:\(h.originPort)/host HTTP/1.1\r\nHost: evil.test\r\nConnection: close\r\n\r\n")
            #expect(response.contains("host=127.0.0.1:\(h.originPort)"))
        }
    }

    @Test func answersExpectContinue() async throws {
        try await withHarness { h in
            let response = try await h.send("POST http://127.0.0.1:\(h.originPort)/hello HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi")
            #expect(response.hasPrefix("HTTP/1.1 100 Continue"))
            #expect(response.contains("hello POST /hello body=hi"))
        }
    }

    @Test func refusesRequestLoopToItself() async throws {
        try await withHarness { h in
            let response = try await h.send("GET http://127.0.0.1:\(h.proxyPort)/ HTTP/1.1\r\nHost: x\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 508"))
        }
    }

    @Test func connectToDeadPortFailsTheTunnel() async throws {
        try await withHarness { h in
            let deadPort = try await TestServers.unusedPort()
            let response = try await h.send("CONNECT 127.0.0.1:\(deadPort) HTTP/1.1\r\nHost: x\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 502"))
            let exchange = try await h.waitForExchange { if $0.kind == .tunnel, case .failed = $0.state { true } else { false } }
            #expect(exchange.duration != nil)
        }
    }

    @Test func refusesToStartOnBusyPort() async throws {
        try await withHarness { h in
            let second = ProxyServer(port: h.originPort) { _ in }
            await #expect(throws: ProxyServer.StartError.self) { try await second.start() }
        }
    }
}

// MARK: - Harness

struct Harness {
    let proxyPort: Int
    let originPort: Int
    let echoPort: Int
    let events: EventLog
    let group: EventLoopGroup

    func send(_ raw: String) async throws -> String {
        try await RawClient.exchange(raw, port: proxyPort, group: group)
    }

    func waitForExchange(_ match: @Sendable (Exchange) -> Bool) async throws -> Exchange {
        for _ in 0..<200 {
            if let found = events.all.last(where: match) { return found }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("No matching exchange; got \(events.all)")
        throw CancellationError()
    }
}

final class EventLog: Sendable {
    private let items = Mutex<[Exchange]>([])
    var all: [Exchange] { items.withLock { $0 } }
    func add(_ exchange: Exchange) { items.withLock { $0.append(exchange) } }
}

func withHarness(limits: ProxyServer.Limits = .init(), _ body: (Harness) async throws -> Void) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let origin = try await TestServers.origin(group: group)
    let echo = try await TestServers.echo(group: group)
    let events = EventLog()
    let proxy = ProxyServer(port: 0, limits: limits) { events.add($0) }
    try await proxy.start()
    let harness = Harness(
        proxyPort: try #require(proxy.boundPort),
        originPort: try #require(origin.localAddress?.port),
        echoPort: try #require(echo.localAddress?.port),
        events: events,
        group: group
    )
    do {
        try await body(harness)
    } catch {
        await proxy.stop()
        throw error
    }
    await proxy.stop()
    try await origin.close()
    try await echo.close()
    try await group.shutdownGracefully()
}

enum TestServers {
    /// `/until-close` answers HTTP/1.0 with no length (body ends at close); anything else echoes method, URI and body.
    static func origin(group: EventLoopGroup) async throws -> Channel {
        try await ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(OriginHandler())
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    /// Reads once, answers `pong:<input>` and closes.
    static func echo(group: EventLoopGroup) async throws -> Channel {
        try await ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(EchoOnceHandler())
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    static func unusedPort() async throws -> Int {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = channel.localAddress!.port!
        try await channel.close()
        try await group.shutdownGracefully()
        return port
    }
}

final class OriginHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private var head: HTTPRequestHead?
    private var body = ""

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
            body = ""
        case .body(let buffer):
            body += String(buffer: buffer)
        case .end:
            guard let head else { return }
            if head.uri == "/chunked" {
                // No Content-Length: the server pipeline's encoder frames it as chunked.
                context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok))), promise: nil)
                if head.method != .HEAD {
                    context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "chunked body")))), promise: nil)
                }
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
                return
            }
            if head.uri == "/mixed-case-chunked" {
                var headers = HTTPHeaders()
                headers.add(name: "Transfer-Encoding", value: "Chunked")
                context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "abc")))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
                return
            }
            if head.uri == "/nocontent" {
                context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .noContent))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
                return
            }
            if head.uri == "/host" {
                body = "host=" + (head.headers.first(name: "host") ?? "")
            }
            if head.uri == "/until-close" {
                let channel = context.channel
                let response = HTTPResponseHead(version: .http1_0, status: .ok)
                context.write(wrapOutboundOut(.head(response)), promise: nil)
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "streamed body")))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
                return
            }
            let text = head.uri == "/host" ? body : "hello \(head.method.rawValue) \(head.uri)" + (body.isEmpty ? "" : " body=\(body)")
            var headers = HTTPHeaders()
            headers.add(name: "content-length", value: String(text.utf8.count))
            context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: text)))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }
    }
}

private final class EchoOnceHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let text = String(buffer: unwrapInboundIn(data))
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: "pong:\(text)"))).whenComplete { _ in
            channel.close(promise: nil)
        }
    }
}

/// Writes raw bytes and returns everything received until the server closes the connection.
enum RawClient {
    static func exchange(_ raw: String, port: Int, group: EventLoopGroup) async throws -> String {
        let collector = CollectHandler()
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(collector)
                }
            }
            .connect(host: "127.0.0.1", port: port)
            .get()
        try await channel.writeAndFlush(ByteBuffer(string: raw))
        try await channel.closeFuture.get()
        return collector.text
    }

    private final class CollectHandler: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        private let received = Mutex("")
        var text: String { received.withLock { $0 } }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let chunk = String(buffer: unwrapInboundIn(data))
            received.withLock { $0 += chunk }
        }
    }
}
