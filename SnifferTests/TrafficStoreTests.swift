import Foundation
import SnifferCore
import Testing
@testable import Sniffer

@MainActor
struct TrafficStoreTests {
    private func exchange(_ id: Int, status: Int? = nil) -> Exchange {
        var exchange = Exchange(id: id, kind: .http, startedAt: Date(), method: "GET", url: "http://x/\(id)", host: "x", port: 80)
        exchange.statusCode = status
        return exchange
    }

    @Test func updatesInPlaceAndKeepsOrder() {
        let store = TrafficStore()
        store.apply([exchange(1), exchange(2)])
        store.apply([exchange(1, status: 200)])
        #expect(store.exchanges.map(\.id) == [1, 2])
        #expect(store.exchange(id: 1)?.statusCode == 200)
    }

    @Test func dropsOldestPastLimit() {
        let store = TrafficStore()
        store.apply((1...(TrafficStore.maxExchanges + 5)).map { exchange($0) })
        #expect(store.exchanges.count == TrafficStore.maxExchanges)
        #expect(store.exchanges.first?.id == 6)
        #expect(store.exchange(id: 6)?.id == 6)
        #expect(store.exchange(id: 1) == nil)
    }

    @Test func clearedExchangesDoNotComeBack() {
        let store = TrafficStore()
        store.apply([exchange(1), exchange(2)])
        store.clear()
        store.apply([exchange(2, status: 200), exchange(3)])
        #expect(store.exchanges.map(\.id) == [3])
    }

    @Test func formatsJSONBodyPretty() {
        var body = Body()
        body.append(Array(#"{"a":1}"#.utf8))
        #expect(ExchangeFormatting.body(body).contains("\"a\" : 1"))
    }
}
