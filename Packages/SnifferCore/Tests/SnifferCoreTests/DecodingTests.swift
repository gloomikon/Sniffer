import Crypto
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import Synchronization
import Testing
import X509
@testable import SnifferCore

/// HTTPS decoding end to end: curl (trusting Sniffer's root) → proxy → TLS origin (trusted by the proxy only
/// through a test root), plus rules on the request and response path.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DecodingTests {
    @Test func decodesHTTPSAndRecordsTheRequest() async throws {
        try await withTLSHarness { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/hello?x=1"], trustSniffer: true)
            #expect(result.status == 0, "curl: \(result.stderr)")
            #expect(result.stdout.contains("hello GET /hello?x=1"))

            let exchange = try await h.waitForExchange { $0.state == .completed }
            #expect(exchange.kind == .http)
            #expect(exchange.url == "https://localhost:\(h.tlsOriginPort)/hello?x=1")
            #expect(exchange.statusCode == 200)
            #expect(String(decoding: exchange.responseBody.data, as: UTF8.self).contains("hello GET"))
        }
    }

    @Test func keepsOneTunnelForSeveralRequests() async throws {
        try await withTLSHarness { h in
            let url = "https://localhost:\(h.tlsOriginPort)/one"
            let result = try h.curl([url, url.replacingOccurrences(of: "one", with: "two")], trustSniffer: true)
            #expect(result.status == 0, "curl: \(result.stderr)")
            #expect(result.stdout.contains("/one") && result.stdout.contains("/two"))
            _ = try await h.waitForExchange { $0.url.hasSuffix("/two") && $0.state == .completed }
        }
    }

    @Test func clientThatDoesNotTrustSnifferIsRecordedAsFailed() async throws {
        try await withTLSHarness { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/hello"], trustSniffer: false)
            #expect(result.status != 0)
            let exchange = try await h.waitForExchange {
                if case .failed = $0.state { return $0.method == "CONNECT" }
                return false
            }
            #expect(exchange.kind == .tunnel)
        }
    }

    @Test func untrustedServerCertificateGivesBadGateway() async throws {
        // The proxy uses the system roots, which don't include the test origin's root.
        try await withTLSHarness(proxyTrustsOrigin: false) { h in
            let result = try h.curl(["-s", "-o", "/dev/null", "-w", "%{http_code}", "https://localhost:\(h.tlsOriginPort)/hello"], trustSniffer: true)
            #expect(result.stdout == "502")
        }
    }

    @Test func hostsNotOnTheDecodeListStayOpaque() async throws {
        try await withTLSHarness(decode: false) { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/hello"], trustSniffer: false, trustOrigin: true)
            #expect(result.status == 0, "curl: \(result.stderr)")
            let exchange = try await h.waitForExchange { $0.kind == .tunnel && $0.state == .completed }
            #expect(exchange.bytesDown > 0)
        }
    }

    @Test func clientAppOnTheListIsDecoded() async throws {
        // curl is outside an app bundle, so its key is its executable path.
        try await withTLSHarness(policy: DecodePolicy(apps: ["/usr/bin/curl"])) { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/app"], trustSniffer: true)
            #expect(result.status == 0, "curl: \(result.stderr)")
            #expect(result.stdout.contains("hello GET /app"))
            let exchange = try await h.waitForExchange { $0.state == .completed }
            #expect(exchange.kind == .http)
            #expect(exchange.client?.decodeKey == "/usr/bin/curl")
        }
    }

    @Test func otherClientAppsStayOpaque() async throws {
        try await withTLSHarness(policy: DecodePolicy(apps: ["com.example.other"])) { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/app"], trustSniffer: false, trustOrigin: true)
            #expect(result.status == 0, "curl: \(result.stderr)")
            let exchange = try await h.waitForExchange { $0.kind == .tunnel && $0.state == .completed }
            #expect(exchange.bytesDown > 0)
        }
    }

    @Test func clientTooSlowToResolveFallsBackToATunnel() async throws {
        // The timer fires long before the process scan answers: decided without the client, so not decoded.
        let policy = DecodePolicy(apps: ["/usr/bin/curl"])
        try await withTLSHarness(policy: policy, clientWaitLimit: .nanoseconds(1)) { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/app"], trustSniffer: false, trustOrigin: true)
            #expect(result.status == 0, "curl: \(result.stderr)")
            let exchange = try await h.waitForExchange { $0.kind == .tunnel && $0.state == .completed }
            #expect(exchange.bytesDown > 0)
        }
    }

    @Test func excludedHostWinsOverTheClientApp() async throws {
        let policy = DecodePolicy(apps: ["/usr/bin/curl"], excluded: ["localhost"])
        try await withTLSHarness(policy: policy) { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/app"], trustSniffer: false, trustOrigin: true)
            #expect(result.status == 0, "curl: \(result.stderr)")
            _ = try await h.waitForExchange { $0.kind == .tunnel && $0.state == .completed }
        }
    }

    @Test func ruleAnswersWithoutTheServer() async throws {
        let rules = FakeInterceptor()
        try await withTLSHarness(interceptor: rules) { h in
            let result = try h.curl(["-i", "https://localhost:\(h.tlsOriginPort)/mock"], trustSniffer: true)
            #expect(result.stdout.contains("HTTP/1.1 418"))
            #expect(result.stdout.contains("{\"mocked\":true}"))
            let exchange = try await h.waitForExchange { $0.state == .completed }
            #expect(exchange.statusCode == 418)
            #expect(exchange.appliedRules == ["Mock"])
        }
    }

    @Test func ruleChangesTheRequestAndRewritesTheResponse() async throws {
        let rules = FakeInterceptor()
        try await withTLSHarness(interceptor: rules) { h in
            let result = try h.curl(["-i", "-X", "PATCH", "--data", "abc", "https://localhost:\(h.tlsOriginPort)/rewrite"], trustSniffer: true)
            // The request reached the origin with the body the rule set, and the 200 became a 401.
            #expect(result.stdout.contains("HTTP/1.1 401"))
            #expect(result.stdout.contains("seen: hello PATCH /rewrite body=changed"))
            let exchange = try await h.waitForExchange { $0.state == .completed }
            #expect(exchange.statusCode == 401)
            #expect(exchange.appliedRules == ["Rewrite", "Rewrite response"])
            // What Sniffer shows is what the client got after the rules, not what the origin sent.
            #expect(String(decoding: exchange.responseBody.data, as: UTF8.self).hasPrefix("seen: hello PATCH /rewrite body=changed"))
            #expect(String(decoding: exchange.requestBody.data, as: UTF8.self) == "changed")
        }
    }

    @Test func ruleDropsTheConnection() async throws {
        let rules = FakeInterceptor()
        try await withTLSHarness(interceptor: rules) { h in
            let result = try h.curl(["https://localhost:\(h.tlsOriginPort)/drop"], trustSniffer: true)
            #expect(result.status != 0)
            let exchange = try await h.waitForExchange {
                if case .failed = $0.state { return $0.url.hasSuffix("/drop") }
                return false
            }
            #expect(exchange.appliedRules == ["Block"])
            #expect(exchange.statusCode == nil)
        }
    }

    @Test func plainHTTPGoesThroughRulesToo() async throws {
        let rules = FakeInterceptor()
        try await withTLSHarness(interceptor: rules) { h in
            let response = try await RawClient.exchange(
                "GET http://127.0.0.1:\(h.plainOriginPort)/mock HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
                port: h.proxyPort,
                group: h.group
            )
            #expect(response.hasPrefix("HTTP/1.1 418"))
            #expect(response.contains("content-length: 15"))
        }
    }

    @Test func leafCertificateHasTheRightShape() throws {
        let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let root = try CertificateAuthority.makeRootCertificate(key: key)
        let authority = try CertificateAuthority(rootCertificate: root, rootKey: key)
        let leaf = try authority.issueLeaf(for: "api.example.com")
        #expect(leaf.issuer == root.subject)
        let names = try #require(try leaf.extensions.subjectAlternativeNames)
        #expect(names.contains(.dnsName("api.example.com")))
        #expect(leaf.notValidAfter.timeIntervalSince(leaf.notValidBefore) < 398 * 24 * 3600)
        let ipLeaf = try authority.issueLeaf(for: "10.0.0.1")
        #expect(try #require(try ipLeaf.extensions.subjectAlternativeNames).count == 1)
        #expect(throws: CertificateAuthority.Failure.self) { try authority.issueLeaf(for: "bad host") }
    }
}

// MARK: - Fake rules

private final class FakeInterceptor: TrafficInterceptor {
    func mightIntercept(method: String, url: String) -> Bool {
        url.hasSuffix("/mock") || url.hasSuffix("/rewrite") || url.hasSuffix("/drop")
    }

    func interceptRequest(_ request: InterceptedRequest) async -> RequestDecision {
        if request.url.hasSuffix("/drop") {
            return .drop(applied: ["Block"])
        }
        if request.url.hasSuffix("/mock") {
            return .respond(
                InterceptedResponse(status: 418, headers: [Header(name: "Content-Type", value: "application/json")], body: Data("{\"mocked\":true}".utf8)),
                applied: ["Mock"]
            )
        }
        var changed = request
        changed.body = Data("changed".utf8)
        return .forward(changed, responseHooks: ["rewrite"], applied: ["Rewrite"])
    }

    func interceptResponse(
        _ request: InterceptedRequest,
        _ response: InterceptedResponse,
        hooks: [String]
    ) async -> (InterceptedResponse, applied: [String]) {
        let seen = String(decoding: response.body, as: UTF8.self)
        return (
            InterceptedResponse(status: 401, headers: [Header(name: "Content-Type", value: "text/plain")], body: Data("seen: \(seen)".utf8)),
            ["Rewrite response"]
        )
    }
}

// MARK: - Harness

private struct TLSHarness {
    let proxyPort: Int
    let tlsOriginPort: Int
    let plainOriginPort: Int
    let snifferRootPEM: URL
    let originRootPEM: URL
    let events: EventLog
    let group: EventLoopGroup

    struct CurlResult {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    func curl(_ arguments: [String], trustSniffer: Bool, trustOrigin: Bool = false) throws -> CurlResult {
        var args = ["-sS", "--max-time", "10", "--noproxy", "", "-x", "http://127.0.0.1:\(proxyPort)"]
        if trustSniffer { args += ["--cacert", snifferRootPEM.path] }
        if trustOrigin { args += ["--cacert", originRootPEM.path] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = args + arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CurlResult(
            status: process.terminationStatus,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self)
        )
    }

    func waitForExchange(_ match: @Sendable (Exchange) -> Bool) async throws -> Exchange {
        for _ in 0..<300 {
            if let found = events.all.last(where: match) { return found }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("No matching exchange; got \(events.all)")
        throw CancellationError()
    }
}

private func makeAuthority() throws -> CertificateAuthority {
    let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
    return try CertificateAuthority(rootCertificate: try CertificateAuthority.makeRootCertificate(key: key), rootKey: key)
}

private func withTLSHarness(
    decode: Bool = true,
    /// Decide by this policy (with client resolution on) instead of `decode`.
    policy: DecodePolicy? = nil,
    /// A cold resolver scans every process; give a loaded machine room unless a test wants the timeout.
    clientWaitLimit: TimeAmount = .seconds(5),
    proxyTrustsOrigin: Bool = true,
    interceptor: (any TrafficInterceptor)? = nil,
    _ body: (TLSHarness) async throws -> Void
) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let sniffer = try makeAuthority()
    let originCA = try makeAuthority()
    let originTLS = try originCA.serverContext(for: "localhost")

    let tlsOrigin = try await ServerBootstrap(group: group)
        .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: originTLS))
                try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                try channel.pipeline.syncOperations.addHandler(OriginHandler())
            }
        }
        .bind(host: "127.0.0.1", port: 0)
        .get()
    let plainOrigin = try await TestServers.origin(group: group)

    let events = EventLog()
    let trustRoots: NIOSSLTrustRoots = proxyTrustsOrigin
        ? .certificates([try NIOSSLCertificate(bytes: try originCA.rootDER, format: .der)])
        : .default
    let proxy = ProxyServer(port: 0, upstreamTrustRoots: trustRoots, resolvesClients: policy != nil) { events.add($0) }
    if let policy {
        var interception = ProxyServer.Interception.policy(policy, authority: sniffer, interceptor: interceptor)
        interception.clientWaitLimit = clientWaitLimit
        proxy.setInterception(interception)
    } else {
        proxy.setInterception(.init(authority: sniffer, shouldDecode: { _, _ in decode }, interceptor: interceptor))
    }
    try await proxy.start()

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sniffer-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let snifferPEM = dir.appendingPathComponent("sniffer.pem")
    let originPEM = dir.appendingPathComponent("origin.pem")
    try sniffer.rootPEM.write(to: snifferPEM, atomically: true, encoding: .utf8)
    try originCA.rootPEM.write(to: originPEM, atomically: true, encoding: .utf8)

    let harness = TLSHarness(
        proxyPort: try #require(proxy.boundPort),
        tlsOriginPort: try #require(tlsOrigin.localAddress?.port),
        plainOriginPort: try #require(plainOrigin.localAddress?.port),
        snifferRootPEM: snifferPEM,
        originRootPEM: originPEM,
        events: events,
        group: group
    )
    var failure: Error?
    do {
        try await body(harness)
    } catch {
        failure = error
    }
    await proxy.stop()
    try? await tlsOrigin.close()
    try? await plainOrigin.close()
    try? FileManager.default.removeItem(at: dir)
    try await group.shutdownGracefully()
    if let failure { throw failure }
}
