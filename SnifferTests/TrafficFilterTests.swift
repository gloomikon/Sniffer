import Foundation
import SnifferCore
import Testing
@testable import Sniffer

@MainActor
struct TrafficFilterTests {
    private func http(_ id: Int, url: String, status: Int? = 200, request: [Header] = [], response: [Header] = []) -> Exchange {
        var exchange = Exchange(id: id, kind: .http, startedAt: Date(), method: "GET", url: url, host: "x", port: 80)
        exchange.statusCode = status
        exchange.requestHeaders = request
        exchange.responseHeaders = response
        exchange.state = .completed
        return exchange
    }

    private func matches(_ exchange: Exchange, _ filter: TrafficFilter) -> Bool {
        filter.matches(exchange, ExchangeMeta(exchange, position: 0), query: TrafficFilter.Query(filter.search))
    }

    @Test func protocolKinds() {
        let plain = http(1, url: "http://x/a")
        let secure = http(2, url: "https://x/a")
        var tunnel = Exchange(id: 3, kind: .tunnel, startedAt: Date(), method: "CONNECT", url: "https://y", host: "y", port: 443)
        tunnel.state = .active
        #expect(matches(plain, TrafficFilter(kind: .http)))
        #expect(!matches(secure, TrafficFilter(kind: .http)))
        #expect(matches(secure, TrafficFilter(kind: .https)))
        #expect(matches(tunnel, TrafficFilter(kind: .https)))
        #expect(matches(tunnel, TrafficFilter(kind: .other)))
        #expect(!matches(tunnel, TrafficFilter(kind: .json)))
    }

    @Test func contentKinds() {
        let json = http(1, url: "http://x/a", response: [Header(name: "Content-Type", value: "application/json")])
        let css = http(2, url: "http://x/a.css", response: [Header(name: "Content-Type", value: "text/css")])
        let html = http(3, url: "http://x/", response: [Header(name: "Content-Type", value: "text/html; charset=utf-8")])
        let image = http(4, url: "http://x/i.png", response: [Header(name: "Content-Type", value: "image/png")])
        let form = http(5, url: "http://x/post", request: [Header(name: "Content-Type", value: "application/x-www-form-urlencoded")])
        let graphql = http(6, url: "http://x/graphql", request: [Header(name: "Content-Type", value: "application/json")])
        #expect(matches(json, TrafficFilter(kind: .json)))
        #expect(matches(css, TrafficFilter(kind: .css)))
        #expect(matches(html, TrafficFilter(kind: .document)))
        #expect(matches(image, TrafficFilter(kind: .media)))
        #expect(matches(form, TrafficFilter(kind: .form)))
        #expect(matches(graphql, TrafficFilter(kind: .graphql)))
        #expect(!matches(graphql, TrafficFilter(kind: .json)))
        #expect(!matches(css, TrafficFilter(kind: .other)))
    }

    @Test func statusFilter() {
        let ok = http(1, url: "http://x/a", status: 200)
        let missing = http(2, url: "http://x/b", status: 404)
        var failed = http(3, url: "http://x/c", status: nil)
        failed.state = .failed("reset")
        #expect(matches(ok, TrafficFilter(status: .success)))
        #expect(!matches(missing, TrafficFilter(status: .success)))
        #expect(matches(missing, TrafficFilter(status: .errors)))
        #expect(matches(failed, TrafficFilter(status: .failed)))
        #expect(!matches(ok, TrafficFilter(status: .failed)))
        var tunnel = Exchange(id: 4, kind: .tunnel, startedAt: Date(), method: "CONNECT", url: "https://y", host: "y", port: 443)
        tunnel.state = .completed
        #expect(matches(tunnel, TrafficFilter(status: .success)))
        #expect(matches(tunnel, TrafficFilter(search: "status:2xx")))
    }

    @Test func appDomainSource() {
        var exchange = http(1, url: "http://api.x/a")
        exchange.host = "api.x"
        exchange.client = Client(pid: 1, name: "Sprava", device: "iPhone 17 Pro", bundleIdentifier: nil, executablePath: "/x")
        #expect(matches(exchange, TrafficFilter(source: .clientHost("iPhone 17 Pro → Sprava", "api.x"))))
        #expect(!matches(exchange, TrafficFilter(source: .clientHost("iPhone 17 Pro → Sprava", "other"))))
        #expect(clientListName("iPhone 17 Pro → Sprava") == "Sprava (iPhone 17 Pro)")
    }
}
