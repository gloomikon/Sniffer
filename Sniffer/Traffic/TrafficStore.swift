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

/// Lowercased fields and kinds of one exchange, computed once when it arrives so filtering is cheap.
nonisolated struct ExchangeMeta: Sendable {
    /// Arrival position since the last reset; never reused, so it orders rows across trims.
    let position: Int
    let url: String
    let host: String
    let client: String?
    let clientLower: String
    let isJSON: Bool
    let isImage: Bool

    init(_ exchange: Exchange, position: Int) {
        self.position = position
        url = exchange.url.lowercased()
        host = exchange.host.lowercased()
        client = exchange.client?.displayName
        clientLower = client?.lowercased() ?? ""
        let responseType = ExchangeFormatting.responseContentType(exchange)
        isImage = responseType.hasPrefix("image/")
        isJSON = responseType.contains("json")
            || (ExchangeFormatting.header("Content-Type", in: exchange.requestHeaders)?.lowercased().contains("json") ?? false)
            || ExchangeFormatting.header("X-Requested-With", in: exchange.requestHeaders) != nil
    }
}

/// What changed since a given revision, for views that filter incrementally.
nonisolated struct TrafficChanges: Sendable {
    var appended: [(Exchange, ExchangeMeta)] = []
    var updated: [(Exchange, ExchangeMeta)] = []
}

/// All captured traffic of this session, in memory only. Cleared on quit.
@Observable
final class TrafficStore {
    /// Oldest exchanges are dropped past this count or this many captured body bytes.
    static let maxExchanges = 20_000
    static let maxBodyBytes = 1024 * 1024 * 1024

    private(set) var exchanges: [Exchange] = []
    /// Parallel to `exchanges`.
    private(set) var meta: [ExchangeMeta] = []
    /// Bumped on every change.
    private(set) var revision = 0
    /// Bumped on clear and reset: incremental consumers must rebuild.
    private(set) var epoch = 0
    /// How many exchanges were trimmed from the front since the last reset (positions below this are gone).
    private(set) var droppedCount = 0
    /// Requests per client display name (`nil` = unknown) and per lowercased host, kept up to date on every change.
    private(set) var clientCounts: [String?: Int] = [:]
    private(set) var hostCounts: [String: Int] = [:]

    @ObservationIgnored private var positionByID: [Int: Int] = [:]
    /// Updates for ids below this were cleared or trimmed; they must not come back as new rows.
    @ObservationIgnored private var floorID = 0
    @ObservationIgnored private var highestID = 0
    @ObservationIgnored private var bodyBytes = 0
    @ObservationIgnored private var nextPosition = 0
    /// Recent batches: (revision, positions appended, ids updated). Enough to catch up a few batches behind.
    @ObservationIgnored private var log: [(revision: Int, appended: Range<Int>, updated: [Int])] = []

    /// Applies a batch of new or updated exchanges, keeping arrival order.
    func apply(_ batch: [Exchange]) {
        guard !batch.isEmpty else { return }
        let firstNew = nextPosition
        var updated: [Int] = []
        var clients = clientCounts
        var hosts = hostCounts
        for exchange in batch {
            if let position = positionByID[exchange.id] {
                let index = position - droppedCount
                let old = meta[index]
                let fresh = ExchangeMeta(exchange, position: position)
                bodyBytes += Self.bodySize(exchange) - Self.bodySize(exchanges[index])
                exchanges[index] = exchange
                meta[index] = fresh
                if old.client != fresh.client {
                    Self.decrement(&clients, old.client)
                    clients[fresh.client, default: 0] += 1
                }
                if old.host != fresh.host {
                    Self.decrement(&hosts, old.host)
                    hosts[fresh.host, default: 0] += 1
                }
                if position < firstNew { updated.append(exchange.id) }
            } else if exchange.id >= floorID {
                let position = nextPosition
                nextPosition += 1
                positionByID[exchange.id] = position
                let fresh = ExchangeMeta(exchange, position: position)
                exchanges.append(exchange)
                meta.append(fresh)
                clients[fresh.client, default: 0] += 1
                hosts[fresh.host, default: 0] += 1
                bodyBytes += Self.bodySize(exchange)
                highestID = max(highestID, exchange.id)
            }
        }
        trimIfNeeded(clients: &clients, hosts: &hosts)
        clientCounts = clients
        hostCounts = hosts
        revision &+= 1
        log.append((revision, firstNew..<nextPosition, updated))
        if log.count > 64 { log.removeFirst(log.count - 64) }
    }

    func clear() {
        exchanges = []
        meta = []
        positionByID = [:]
        bodyBytes = 0
        clientCounts = [:]
        hostCounts = [:]
        droppedCount = nextPosition
        floorID = highestID + 1
        log = []
        epoch &+= 1
        revision &+= 1
    }

    /// Forgets everything, including the id floor. Used when a new proxy session restarts ids at 1.
    func reset() {
        clear()
        floorID = 0
        highestID = 0
    }

    func exchange(id: Exchange.ID) -> Exchange? {
        positionByID[id].map { exchanges[$0 - droppedCount] }
    }

    func position(of id: Exchange.ID) -> Int? {
        positionByID[id]
    }

    /// Batches applied after `revision`, or nil when the caller must rebuild (cleared, or too far behind).
    func changes(since revision: Int, epoch: Int) -> TrafficChanges? {
        guard epoch == self.epoch else { return nil }
        if revision == self.revision { return TrafficChanges() }
        let pending = log.filter { $0.revision > revision }
        guard let first = pending.first, first.revision == revision &+ 1 else { return nil }
        var changes = TrafficChanges()
        let appendStart = max(pending.map(\.appended.lowerBound).min() ?? nextPosition, droppedCount)
        for position in appendStart..<nextPosition {
            let index = position - droppedCount
            changes.appended.append((exchanges[index], meta[index]))
        }
        var seen = Set<Int>()
        for id in pending.flatMap(\.updated) where seen.insert(id).inserted {
            guard let position = positionByID[id], position < appendStart else { continue }
            let index = position - droppedCount
            changes.updated.append((exchanges[index], meta[index]))
        }
        return changes
    }

    private func trimIfNeeded(clients: inout [String?: Int], hosts: inout [String: Int]) {
        var drop = max(0, exchanges.count - Self.maxExchanges)
        var bytesAfter = bodyBytes - exchanges.prefix(drop).reduce(0) { $0 + Self.bodySize($1) }
        while bytesAfter > Self.maxBodyBytes, drop < exchanges.count - 1 {
            bytesAfter -= Self.bodySize(exchanges[drop])
            drop += 1
        }
        guard drop > 0 else { return }
        // Rows are in arrival order, not id order: the floor must clear every dropped id.
        var highestDropped = 0
        for index in 0..<drop {
            let id = exchanges[index].id
            highestDropped = max(highestDropped, id)
            positionByID[id] = nil
            Self.decrement(&clients, meta[index].client)
            Self.decrement(&hosts, meta[index].host)
        }
        exchanges.removeFirst(drop)
        meta.removeFirst(drop)
        droppedCount += drop
        bodyBytes = bytesAfter
        floorID = max(floorID, highestDropped + 1)
    }

    private static func decrement<Key: Hashable>(_ counts: inout [Key: Int], _ key: Key) {
        guard let count = counts[key] else { return }
        counts[key] = count > 1 ? count - 1 : nil
    }

    private static func bodySize(_ exchange: Exchange) -> Int {
        exchange.requestBody.data.count + exchange.responseBody.data.count
    }
}
