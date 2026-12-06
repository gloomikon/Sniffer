import Foundation
import Observation
import SnifferCore

/// What the sidebar points at.
nonisolated enum SidebarItem: Hashable, Sendable {
    case all
    /// A pinned domain pattern: `api.x.com` or `*.x.com`.
    case pinned(String)
    /// Grouped by `Client.displayName`; `nil` = unknown process.
    case client(String?)
    case host(String)
}

nonisolated enum KindFilter: String, CaseIterable, Identifiable, Sendable {
    case all, json, images, errors, failed

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All"
        case .json: "XHR / JSON"
        case .images: "Images"
        case .errors: "Errors"
        case .failed: "Failed"
        }
    }

    var help: String {
        switch self {
        case .all: "Every request"
        case .json: "JSON and XHR requests"
        case .images: "Image responses"
        case .errors: "Responses with status 4xx and 5xx"
        case .failed: "Requests that failed: connection errors, TLS failures, closed early"
        }
    }
}

/// Everything that narrows the request list. Sendable so it can run off the main actor.
nonisolated struct TrafficFilter: Equatable, Sendable {
    static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "CONNECT"]

    var source: SidebarItem = .all
    var kind: KindFilter = .all
    var method: String?
    var search = ""

    var isEmpty: Bool {
        source == .all && kind == .all && method == nil && search.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Parsed search: `status:4xx`, `status:404`, `method:post`, `host:x`; other words must appear in the
    /// URL, the client name, a rule name or (first 256 KB of) a body. Case-insensitive.
    struct Query: Sendable {
        var words: [String] = []
        var needles: [[UInt8]] = []
        var statusPrefix: String?
        var method: String?
        var host: String?

        init(_ text: String) {
            for token in text.split(whereSeparator: \.isWhitespace).map(String.init) {
                let lower = token.lowercased()
                if lower.hasPrefix("status:") {
                    statusPrefix = String(lower.dropFirst(7)).replacingOccurrences(of: "x", with: "")
                } else if lower.hasPrefix("method:") {
                    method = String(lower.dropFirst(7)).uppercased()
                } else if lower.hasPrefix("host:") {
                    host = String(lower.dropFirst(5))
                } else {
                    words.append(lower)
                }
            }
            needles = words.map { Array($0.utf8) }
        }
    }

    func matches(_ exchange: Exchange, _ meta: ExchangeMeta, query: Query) -> Bool {
        switch source {
        case .all: break
        case .pinned(let pattern):
            guard DecodePolicy.matches(meta.host, pattern: pattern) else { return false }
        case .client(let name):
            guard meta.client == name else { return false }
        case .host(let host):
            guard meta.host == host else { return false }
        }
        if let method, exchange.method != method { return false }
        switch kind {
        case .all: break
        case .json:
            guard meta.isJSON else { return false }
        case .images:
            guard meta.isImage else { return false }
        case .errors:
            guard let code = exchange.statusCode, code >= 400 else { return false }
        case .failed:
            guard case .failed = exchange.state else { return false }
        }
        if let method = query.method, !method.isEmpty, exchange.method != method { return false }
        if let host = query.host, !host.isEmpty, !meta.host.contains(host) { return false }
        if let prefix = query.statusPrefix, !prefix.isEmpty {
            guard let code = exchange.statusCode, String(code).hasPrefix(prefix) else { return false }
        }
        for (word, needle) in zip(query.words, query.needles) where !Self.contains(exchange, meta, word, needle) {
            return false
        }
        return true
    }

    private static let bodySearchLimit = 256 * 1024

    private static func contains(_ exchange: Exchange, _ meta: ExchangeMeta, _ word: String, _ needle: [UInt8]) -> Bool {
        if meta.url.contains(word) || meta.clientLower.contains(word) { return true }
        if exchange.appliedRules.contains(where: { $0.lowercased().contains(word) }) { return true }
        for body in [exchange.requestBody.data, exchange.responseBody.data] where !body.isEmpty {
            if ByteSearch.containsCaseInsensitive(body.prefix(bodySearchLimit), needle) { return true }
        }
        return false
    }
}

/// ASCII case-insensitive substring search over raw bytes (no String decoding of bodies).
nonisolated enum ByteSearch {
    /// `needle` must already be lowercase.
    static func containsCaseInsensitive(_ haystack: Data, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard haystack.count >= needle.count else { return false }
        return haystack.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let count = raw.count
            let first = needle[0]
            let firstUpper = (0x61...0x7A).contains(first) ? first - 0x20 : first
            let last = count - needle.count
            var index = 0
            while index <= last {
                // memchr for the rarer of the two cases would be faster; this loop is plenty for 256 KB.
                let byte = base[index]
                if byte == first || byte == firstUpper {
                    var matched = true
                    var offset = 1
                    while offset < needle.count {
                        var other = base[index + offset]
                        if (0x41...0x5A).contains(other) { other += 0x20 }
                        if other != needle[offset] {
                            matched = false
                            break
                        }
                        offset += 1
                    }
                    if matched { return true }
                }
                index += 1
            }
            return false
        }
    }
}

nonisolated struct SourceCount: Hashable, Sendable {
    var name: String?
    var count: Int
}

/// The filtered request list. Rebuilds off the main actor when the filter changes or the store was cleared;
/// otherwise filters only the rows that arrived or changed since the last pass and merges them in.
@Observable
final class TrafficListModel {
    private(set) var rows: [Exchange] = []
    /// Changes whenever `rows` changes; the table reloads on it.
    private(set) var generation = 0
    private(set) var anyRules = false
    /// The count `rows` was filtered from.
    private(set) var total = 0

    @ObservationIgnored private var positions: [Int] = []
    @ObservationIgnored private var store: TrafficStore?
    @ObservationIgnored private var filter = TrafficFilter()
    @ObservationIgnored private var filterChanged = true
    @ObservationIgnored private var processedRevision = -1
    @ObservationIgnored private var processedEpoch = -1
    @ObservationIgnored private var running = false

    func attach(_ store: TrafficStore) {
        guard self.store !== store else { return }
        self.store = store
        observe()
        process()
    }

    func setFilter(_ filter: TrafficFilter) {
        guard filter != self.filter else { return }
        self.filter = filter
        filterChanged = true
        process()
    }

    /// Watches the store's revision without making any view depend on it.
    private func observe() {
        guard let store else { return }
        withObservationTracking {
            _ = store.revision
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observe()
                self?.process()
            }
        }
    }

    private func process() {
        guard !running, let store else { return }
        guard filterChanged || store.revision != processedRevision || store.epoch != processedEpoch else { return }
        running = true
        let filter = filter
        let revision = store.revision
        let epoch = store.epoch
        if !filterChanged, epoch == processedEpoch, let changes = store.changes(since: processedRevision, epoch: epoch) {
            Task {
                let (appended, updated) = await Task.detached(priority: .userInitiated) {
                    let query = TrafficFilter.Query(filter.search)
                    let appended = changes.appended.filter { filter.matches($0.0, $0.1, query: query) }
                    let updated = changes.updated.map { ($0.0, $0.1, filter.matches($0.0, $0.1, query: query)) }
                    return (appended, updated)
                }.value
                merge(appended: appended, updated: updated)
                finish(revision: revision, epoch: epoch)
            }
        } else {
            filterChanged = false
            let exchanges = store.exchanges
            let meta = store.meta
            Task {
                let (rows, positions) = await Task.detached(priority: .userInitiated) {
                    let query = TrafficFilter.Query(filter.search)
                    var rows: [Exchange] = []
                    var positions: [Int] = []
                    if filter.isEmpty {
                        rows = exchanges
                        positions = meta.map(\.position)
                    } else {
                        for (exchange, info) in zip(exchanges, meta) where filter.matches(exchange, info, query: query) {
                            rows.append(exchange)
                            positions.append(info.position)
                        }
                    }
                    return (rows, positions)
                }.value
                self.rows = rows
                self.positions = positions
                anyRules = rows.contains { !$0.appliedRules.isEmpty }
                pruneDropped()
                generation += 1
                finish(revision: revision, epoch: epoch)
            }
        }
    }

    private func merge(appended: [(Exchange, ExchangeMeta)], updated: [(Exchange, ExchangeMeta, Bool)]) {
        var rows = self.rows
        var positions = self.positions
        var changed = false
        for (exchange, meta, matches) in updated {
            let index = Self.lowerBound(positions, meta.position)
            let present = index < positions.count && positions[index] == meta.position
            if present, matches {
                rows[index] = exchange
            } else if present {
                rows.remove(at: index)
                positions.remove(at: index)
            } else if matches {
                rows.insert(exchange, at: index)
                positions.insert(meta.position, at: index)
            } else {
                continue
            }
            changed = true
            if matches, !exchange.appliedRules.isEmpty { anyRules = true }
        }
        for (exchange, meta) in appended {
            let index = Self.lowerBound(positions, meta.position)
            if index < positions.count, positions[index] == meta.position {
                rows[index] = exchange
            } else {
                rows.insert(exchange, at: index)
                positions.insert(meta.position, at: index)
            }
            if !exchange.appliedRules.isEmpty { anyRules = true }
            changed = true
        }
        if changed {
            self.rows = rows
            self.positions = positions
        }
        if pruneDropped() || changed { generation += 1 }
    }

    /// Removes rows the store trimmed since they were filtered.
    @discardableResult
    private func pruneDropped() -> Bool {
        guard let store else { return false }
        let cut = Self.lowerBound(positions, store.droppedCount)
        guard cut > 0 else { return false }
        rows.removeFirst(cut)
        positions.removeFirst(cut)
        return true
    }

    private func finish(revision: Int, epoch: Int) {
        processedRevision = revision
        processedEpoch = epoch
        total = store?.exchanges.count ?? 0
        running = false
        process()
    }

    private static func lowerBound(_ values: [Int], _ target: Int) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let mid = (low + high) / 2
            if values[mid] < target { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
