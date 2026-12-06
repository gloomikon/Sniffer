import Testing
@testable import SnifferCore

struct ProxyTargetTests {
    @Test func parsesAbsoluteURIWithDefaultPort() throws {
        let target = try #require(ProxyTarget(absoluteURI: "http://Example.com/a/b?x=1&y=%20"))
        #expect(target.host == "example.com")
        #expect(target.port == 80)
        #expect(target.path == "/a/b?x=1&y=%20")
        #expect(target.hostHeader == "example.com")
    }

    @Test func parsesExplicitPortAndQueryWithoutPath() throws {
        let target = try #require(ProxyTarget(absoluteURI: "http://127.0.0.1:8080?q=1"))
        #expect(target.host == "127.0.0.1")
        #expect(target.port == 8080)
        #expect(target.path == "/?q=1")
        #expect(target.hostHeader == "127.0.0.1:8080")
    }

    @Test func dropsFragmentAndUserInfo() throws {
        let target = try #require(ProxyTarget(absoluteURI: "http://user:pw@host.test/p#frag"))
        #expect(target.host == "host.test")
        #expect(target.path == "/p")
    }

    @Test func rejectsNonHTTPAndOriginForm() {
        #expect(ProxyTarget(absoluteURI: "/just/a/path") == nil)
        #expect(ProxyTarget(absoluteURI: "https://example.com/") == nil)
        #expect(ProxyTarget(absoluteURI: "http://:80/") == nil)
        #expect(ProxyTarget(absoluteURI: "http://host:99999/") == nil)
    }

    @Test func parsesConnectAuthority() throws {
        let v4 = try #require(ProxyTarget(connectAuthority: "api.example.com:443"))
        #expect(v4.host == "api.example.com")
        #expect(v4.port == 443)

        let v6 = try #require(ProxyTarget(connectAuthority: "[::1]:8443"))
        #expect(v6.host == "::1")
        #expect(v6.port == 8443)
        #expect(v6.hostHeader == "[::1]:8443")

        #expect(ProxyTarget(connectAuthority: "no-port.example.com") == nil)
    }
}

struct BodyTests {
    @Test func capsStoredBytesButCountsAll() {
        var body = Body()
        body.append([UInt8](repeating: 1, count: Body.captureLimit - 2))
        body.append([UInt8](repeating: 2, count: 10))
        #expect(body.data.count == Body.captureLimit)
        #expect(body.totalSize == Body.captureLimit + 8)
        #expect(body.isTruncated)
    }
}
