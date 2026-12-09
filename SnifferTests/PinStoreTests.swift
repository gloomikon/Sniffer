import Foundation
import SnifferCore
import Testing
@testable import Sniffer

@MainActor
struct PinStoreTests {
    @Test func pinnedAppsAreKeptAndFilterTheList() throws {
        let suite = "PinStoreTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pins = PinStore(defaults: defaults)
        pins.pin("api.example.com")
        pins.toggle(app: "iPhone 17 → Sprava")
        let reloaded = PinStore(defaults: defaults)
        #expect(reloaded.apps == ["iPhone 17 → Sprava"])
        #expect(reloaded.hosts == ["api.example.com"])
        reloaded.toggle(app: "iPhone 17 → Sprava")
        #expect(PinStore(defaults: defaults).apps.isEmpty)

        var exchange = Exchange(id: 1, kind: .http, startedAt: Date(), method: "GET", url: "http://x/", host: "x", port: 80)
        exchange.client = Client(pid: 1, name: "Sprava", device: "iPhone 17", bundleIdentifier: nil, executablePath: "/x")
        let meta = ExchangeMeta(exchange, position: 0)
        func shown(_ app: String) -> Bool {
            let filter = TrafficFilter(source: .pinnedApp(app))
            return filter.matches(exchange, meta, query: TrafficFilter.Query(filter.search))
        }
        #expect(shown("iPhone 17 → Sprava"))
        #expect(!shown("Safari"))
    }
}
