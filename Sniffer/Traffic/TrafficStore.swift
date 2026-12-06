import Foundation
import Observation
import SnifferCore
import Synchronization

/// Collects exchange updates from proxy threads; the store drains it on the main actor in batches.
nonisolated final class TrafficFeed: Sendable {
    private let pending = Mutex<[Exchange]>([])

    func push(_ exchange: Exchange) {
        pending.withLock { $0.append(exchange) }
    }

    func drain() -> [Exchange] {
        pending.withLock { items in
            defer { items = [] }
            return items
        }
    }
}

/// All captured traffic of this session, in memory only. Cleared on quit.
@Observable
final class TrafficStore {
    /// Oldest exchanges are dropped past this count or this many captured body bytes.
    static let maxExchanges = 20_000
    static let maxBodyBytes = 1024 * 1024 * 1024

    private(set) var exchanges: [Exchange] = []
    private var indexByID: [Int: Int] = [:]
    /// Updates for ids below this were cleared or trimmed; they must not come back as new rows.
    private var floorID = 0
    private var highestID = 0
    private var bodyBytes = 0

    /// Applies a batch of new or updated exchanges, keeping arrival order.
    func apply(_ batch: [Exchange]) {
        guard !batch.isEmpty else { return }
        for exchange in batch {
            if let index = indexByID[exchange.id] {
                bodyBytes += Self.bodySize(exchange) - Self.bodySize(exchanges[index])
                exchanges[index] = exchange
            } else if exchange.id >= floorID {
                indexByID[exchange.id] = exchanges.count
                exchanges.append(exchange)
                bodyBytes += Self.bodySize(exchange)
                highestID = max(highestID, exchange.id)
            }
        }
        trimIfNeeded()
    }

    func clear() {
        exchanges = []
        indexByID = [:]
        bodyBytes = 0
        floorID = highestID + 1
    }

    /// Forgets everything, including the id floor. Used when a new proxy session restarts ids at 1.
    func reset() {
        clear()
        floorID = 0
        highestID = 0
    }

    func exchange(id: Exchange.ID) -> Exchange? {
        indexByID[id].map { exchanges[$0] }
    }

    private func trimIfNeeded() {
        var drop = max(0, exchanges.count - Self.maxExchanges)
        var bytesAfter = bodyBytes - exchanges.prefix(drop).reduce(0) { $0 + Self.bodySize($1) }
        while bytesAfter > Self.maxBodyBytes, drop < exchanges.count - 1 {
            bytesAfter -= Self.bodySize(exchanges[drop])
            drop += 1
        }
        guard drop > 0 else { return }
        // Rows are in arrival order, not id order: the floor must clear every dropped id.
        let highestDropped = exchanges.prefix(drop).map(\.id).max() ?? 0
        exchanges.removeFirst(drop)
        bodyBytes = bytesAfter
        floorID = max(floorID, highestDropped + 1)
        indexByID = Dictionary(uniqueKeysWithValues: exchanges.enumerated().map { ($1.id, $0) })
    }

    private static func bodySize(_ exchange: Exchange) -> Int {
        exchange.requestBody.data.count + exchange.responseBody.data.count
    }
}
