import Foundation
import Observation
import SnifferCore

/// What the sidebar points at.
nonisolated enum SidebarItem: Hashable, Sendable {
    case all
    /// A pinned domain pattern: `api.x.com` or `*.x.com`.
    case pinned(String)
    /// A pinned app, by `Client.displayName`.
    case pinnedApp(String)
    /// Grouped by `Client.displayName`; `nil` = unknown process.
    case client(String?)
    /// One domain of one app (a child row under Apps).
    case clientHost(String?, String)
    case host(String)
}

/// The type filter bar: protocol, then content type (like the request list of other proxies).
nonisolated enum KindFilter: String, CaseIterable, Identifiable, Sendable {
    case all, http, https, websocket, json, form, xml, js, css, graphql, document, media, other

    var id: Self { self }

    static let protocols: [KindFilter] = [.http, .https, .websocket]
    static let contentTypes: [KindFilter] = [.json, .form, .xml, .js, .css, .graphql, .document, .media, .other]

    var title: String {
        switch self {
        case .all: "All"
        case .http: "HTTP"
        case .https: "HTTPS"
        case .websocket: "WebSocket"
        case .json: "JSON"
        case .form: "Form"
        case .xml: "XML"
        case .js: "JS"
        case .css: "CSS"
        case .graphql: "GraphQL"
        case .document: "Document"
        case .media: "Media"
        case .other: "Other"
        }
    }

    var help: String {
        switch self {
        case .all: "Every request"
        case .http: "Plain HTTP requests"
        case .https: "HTTPS requests, decoded or not"
        case .websocket: "WebSocket upgrades"
        case .json: "JSON requests and responses"
        case .form: "URL-encoded and multipart form requests"
        case .xml: "XML responses"
        case .js: "JavaScript responses"
        case .css: "Stylesheets"
        case .graphql: "GraphQL requests"
        case .document: "HTML documents"
        case .media: "Images, video, audio and fonts"
        case .other: "Everything not in the types above"
        }
    }

    /// Content kinds of one exchange, from its headers and URL. Cheap: a few header lookups.
    static func contentKind(_ exchange: Exchange, meta: ExchangeMeta) -> KindFilter {
        // GraphQL and forms first: both usually get JSON back.
        let request = header("content-type", in: exchange.requestHeaders)?.lowercased() ?? ""
        if request.contains("graphql") || meta.url.contains("graphql") { return .graphql }
        if request.hasPrefix("application/x-www-form-urlencoded") || request.hasPrefix("multipart/form-data") { return .form }
        if meta.isJSON { return .json }
        let response = header("content-type", in: exchange.responseHeaders)?.lowercased() ?? ""
        if response.contains("javascript") || response.contains("ecmascript") { return .js }
        if response.hasPrefix("text/css") { return .css }
        if response.hasPrefix("text/html") || response.contains("xhtml") { return .document }
        if response.contains("xml") { return .xml }
        if response.hasPrefix("image/") || response.hasPrefix("video/") || response.hasPrefix("audio/")
            || response.hasPrefix("font/") || response.contains("font-woff") {
            return .media
        }
        return .other
    }

    /// Header value by lowercase ASCII name, without Foundation's case-insensitive compare
    /// (this runs for every row on each filter pass).
    static func header(_ lowercaseName: String, in headers: [Header]) -> String? {
        let wanted = lowercaseName.utf8
        for header in headers where header.name.utf8.count == wanted.count {
            var equal = true
            for (byte, other) in zip(header.name.utf8, wanted) {
                let lower = (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
                if lower != other {
                    equal = false
                    break
                }
            }
            if equal { return header.value }
        }
        return nil
    }

    static func isWebSocket(_ exchange: Exchange) -> Bool {
        if exchange.statusCode == 101 { return true }
        return header("upgrade", in: exchange.requestHeaders)?.lowercased() == "websocket"
    }
}

/// The status the list shows: an encrypted tunnel that completed counts as 200 (the server answered CONNECT).
nonisolated func effectiveStatus(_ exchange: Exchange) -> Int? {
    if exchange.kind == .tunnel, exchange.state == .completed { return 200 }
    return exchange.statusCode
}

/// Status narrowing from the Filter row.
nonisolated enum StatusFilter: String, CaseIterable, Identifiable, Sendable {
    case any, success, errors, failed

    var id: Self { self }

    var title: String {
        switch self {
        case .any: "Any Status"
        case .success: "2xx Success"
        case .errors: "4xx and 5xx"
        case .failed: "Failed"
        }
    }
}

/// Everything that narrows the request list. Sendable so it can run off the main actor.
nonisolated struct TrafficFilter: Equatable, Sendable {
    static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "CONNECT"]

    var source: SidebarItem = .all
    var kind: KindFilter = .all
    var status: StatusFilter = .any
    var method: String?
    var search = ""

    var isEmpty: Bool {
        source == .all && kind == .all && status == .any && method == nil && search.trimmingCharacters(in: .whitespaces).isEmpty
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
        case .pinnedApp(let name):
            guard meta.client == name else { return false }
        case .pinned(let pattern):
            guard DecodePolicy.matches(meta.host, pattern: pattern) else { return false }
        case .client(let name):
            guard meta.client == name else { return false }
        case .clientHost(let name, let host):
            guard meta.client == name, meta.host == host else { return false }
        case .host(let host):
            guard meta.host == host else { return false }
        }
        if let method, exchange.method != method { return false }
        switch kind {
        case .all: break
        case .http:
            guard exchange.url.hasPrefix("http://") else { return false }
        case .https:
            guard exchange.url.hasPrefix("https://") else { return false }
        case .websocket:
            guard KindFilter.isWebSocket(exchange) else { return false }
        default:
            guard exchange.kind == .http, KindFilter.contentKind(exchange, meta: meta) == kind else {
                // Encrypted tunnels have no content type: they count as Other.
                return kind == .other && exchange.kind == .tunnel
            }
        }
        switch status {
        case .any: break
        case .success:
            guard let code = effectiveStatus(exchange), (200..<300).contains(code) else { return false }
        case .errors:
            guard let code = exchange.statusCode, code >= 400 else { return false }
        case .failed:
            guard case .failed = exchange.state else { return false }
        }
        if let method = query.method, !method.isEmpty, exchange.method != method { return false }
        if let host = query.host, !host.isEmpty, !meta.host.contains(host) { return false }
        if let prefix = query.statusPrefix, !prefix.isEmpty {
            guard let code = effectiveStatus(exchange), String(code).hasPrefix(prefix) else { return false }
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
    /// The request that arrived last in the whole store (unfiltered) when `rows` was built, and its arrival
    /// position (never reused, so it only grows): Auto Select tells new arrivals from filter changes with it.
    private(set) var newestID = 0
    private(set) var newestPosition = -1

    /// Arrival position of each row (ascending) and a stamp that changes whenever that row's content does:
    /// the table diffs them to insert, remove and redraw only what changed.
    @ObservationIgnored private(set) var positions: [Int] = []
    @ObservationIgnored private(set) var stamps: [Int] = []
    @ObservationIgnored private var nextStamp = 0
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
        let newest = (id: store.exchanges.last?.id ?? 0, position: store.meta.last?.position ?? -1)
        if !filterChanged, epoch == processedEpoch, let changes = store.changes(since: processedRevision, epoch: epoch) {
            Task {
                let (appended, updated) = await Task.detached(priority: .userInitiated) {
                    let query = TrafficFilter.Query(filter.search)
                    let appended = changes.appended.filter { filter.matches($0.0, $0.1, query: query) }
                    let updated = changes.updated.map { ($0.0, $0.1, filter.matches($0.0, $0.1, query: query)) }
                    return (appended, updated)
                }.value
                merge(appended: appended, updated: updated)
                finish(revision: revision, epoch: epoch, newest: newest)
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
                let base = nextStamp + 1   // past every stamp merge() handed out
                stamps = rows.indices.map { base + $0 }
                nextStamp += rows.count
                anyRules = rows.contains { !$0.appliedRules.isEmpty }
                pruneDropped()
                generation += 1
                finish(revision: revision, epoch: epoch, newest: newest)
            }
        }
    }

    private func merge(appended: [(Exchange, ExchangeMeta)], updated: [(Exchange, ExchangeMeta, Bool)]) {
        var rows = self.rows
        var positions = self.positions
        var stamps = self.stamps
        var changed = false
        func stamp() -> Int { nextStamp += 1; return nextStamp }
        for (exchange, meta, matches) in updated {
            let index = Self.lowerBound(positions, meta.position)
            let present = index < positions.count && positions[index] == meta.position
            if present, matches {
                rows[index] = exchange
                stamps[index] = stamp()
            } else if present {
                rows.remove(at: index)
                positions.remove(at: index)
                stamps.remove(at: index)
            } else if matches {
                rows.insert(exchange, at: index)
                positions.insert(meta.position, at: index)
                stamps.insert(stamp(), at: index)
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
                stamps[index] = stamp()
            } else {
                rows.insert(exchange, at: index)
                positions.insert(meta.position, at: index)
                stamps.insert(stamp(), at: index)
            }
            if !exchange.appliedRules.isEmpty { anyRules = true }
            changed = true
        }
        if changed {
            self.rows = rows
            self.positions = positions
            self.stamps = stamps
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
        stamps.removeFirst(cut)
        return true
    }

    private func finish(revision: Int, epoch: Int, newest: (id: Int, position: Int)) {
        if newest.position > newestPosition {
            newestID = newest.id
            newestPosition = newest.position
        }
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
