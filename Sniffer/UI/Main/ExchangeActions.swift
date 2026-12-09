import AppKit
import SnifferCore
import SnifferRules
import SwiftUI

/// Rules prefilled from a captured exchange ("Map Local from this response…", "Script from this request…").
enum RuleDrafts {
    /// `host[:port]/path` as a wildcard pattern: no scheme (matches http and https), no query (matches any).
    static func pattern(for exchange: Exchange) -> String {
        var path = URLComponents(string: exchange.url)?.percentEncodedPath ?? "/"
        if path.isEmpty { path = "/" }
        let isDefaultPort = exchange.port == 80 || exchange.port == 443
        let authority = isDefaultPort ? exchange.host : "\(exchange.host):\(exchange.port)"
        return escapeWildcard(authority + path)
    }

    static func escapeWildcard(_ text: String) -> String {
        var out = ""
        for character in text {
            if character == "*" || character == "?" || character == "\\" { out.append("\\") }
            out.append(character)
        }
        return out
    }

    static func name(for exchange: Exchange) -> String {
        let path = URLComponents(string: exchange.url)?.path ?? ""
        return "\(exchange.method) \(path.isEmpty ? exchange.host : path)"
    }

    /// Response headers that describe a stored, decoded body (no transfer framing or compression).
    private static let droppedHeaders: Set<String> = [
        "content-length", "content-encoding", "transfer-encoding", "connection", "keep-alive", "date", "set-cookie",
    ]

    static func mapLocal(from exchange: Exchange) -> (Rule, String?) {
        let headers = exchange.responseHeaders
            .filter { !droppedHeaders.contains($0.name.lowercased()) }
            .map { RuleHeader(name: $0.name, value: $0.value) }
        let rule = Rule(
            name: name(for: exchange),
            kind: .mapLocal,
            method: exchange.method,
            pattern: pattern(for: exchange),
            mapLocal: MapLocalConfig(status: min(max(exchange.statusCode ?? 200, 200), 599), headers: headers)
        )
        return (rule, decodedText(exchange.responseBody, headers: exchange.responseHeaders) ?? "")
    }

    /// A new rule of `kind` with example values, for "New Rule" buttons.
    static func blank(_ kind: RuleKind) -> (Rule, String?) {
        var rule = Rule(name: "New \(kind.title)", kind: kind, pattern: "api.example.com/v1/*")
        var content: String?
        switch kind {
        case .mapLocal:
            rule.mapLocal = MapLocalConfig(status: 200, headers: [RuleHeader(name: "Content-Type", value: "application/json")])
            content = "{\n  \"ok\": true\n}\n"
        case .mapRemote:
            rule.pattern = "api.example.com/*"
            rule.mapRemote = MapRemoteConfig(destination: "http://localhost:3000")
        case .block:
            rule.pattern = "ads.example.com/*"
            rule.block = BlockConfig()
        case .script:
            content = scriptTemplate
        }
        return (rule, content)
    }

    static func script(from exchange: Exchange) -> (Rule, String) {
        let rule = Rule(
            name: name(for: exchange),
            kind: .script,
            method: exchange.method,
            pattern: pattern(for: exchange)
        )
        return (rule, scriptTemplate)
    }

    /// The body as text after undoing Content-Encoding; JSON is re-indented for editing.
    static func decodedText(_ body: SnifferCore.Body, headers: [Header]) -> String? {
        guard body.totalSize > 0 else { return nil }
        var data = body.data
        if let encoding = ExchangeFormatting.header("Content-Encoding", in: headers)?.lowercased(),
           let decoded = BodyFormatter.decompress(data, encoding: encoding) {
            data = decoded
        }
        if (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil {
            return BodyFormatter.prettyJSON(data)
        }
        return String(data: data, encoding: .utf8)
    }

    static let scriptTemplate = """
    // Sniffer script rule. Full API: Help ▸ Scripting Help (SCRIPTING.md).

    // Runs before the request is sent. Change req in place and return nothing to forward it,
    // or return { status, headers, json | body } to answer without contacting the server.
    function onRequest(req, ctx) {
      // if (!ctx.state.seen) {
      //   ctx.state.seen = true;
      //   return { status: 401, json: { error: "2fa_required", token: jwt.sign({ sub: "1" }) } };
      // }
    }

    // Runs on the real response. Change res in place, or return a new response object.
    function onResponse(req, res, ctx) {
      // const body = res.json();
      // if (body) { body.plan = "premium"; res.setJSON(body); }
      // console.log("status", res.status);
    }

    """
}

/// Actions on one exchange, shared by the row context menu, the detail pane and the menu bar.
/// A class created once per window, so views holding it keep diffing cheaply.
@Observable
final class ExchangeActions {
    let model: AppModel
    let pins: PinStore
    let router: AppRouter
    @ObservationIgnored var openWindow: OpenWindowAction?

    /// Rule creation failure, shown as an alert.
    var errorMessage: String?
    /// Short confirmation shown at the bottom of the window ("Repeat the request…").
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init(model: AppModel, pins: PinStore, router: AppRouter) {
        self.model = model
        self.pins = pins
        self.router = router
    }

    var certificates: CertificateController { model.certificates }

    func copyURL(_ exchange: Exchange) { Pasteboard.copy(exchange.url) }

    func copyCurl(_ exchange: Exchange) { Pasteboard.copy(ExchangeFormatting.curl(exchange)) }

    func copyResponseBody(_ exchange: Exchange) {
        if let text = RuleDrafts.decodedText(exchange.responseBody, headers: exchange.responseHeaders) {
            Pasteboard.copy(text)
        }
    }

    /// The decode list has this exact host (so "Stop Decoding" can remove it).
    func isDecodedByList(_ host: String) -> Bool {
        certificates.policy.hosts.contains { $0.caseInsensitiveCompare(host) == .orderedSame }
    }

    func isExcluded(_ host: String) -> Bool {
        certificates.policy.excluded.contains { DecodePolicy.matches(host.lowercased(), pattern: $0) }
    }

    func canDecode(_ host: String) -> Bool {
        !certificates.policy.shouldDecode(host) && !isExcluded(host)
    }

    func decode(host: String) {
        certificates.decode(host: host.lowercased())
        show("Decoding HTTPS for \(host). Repeat the request in your app to see it decoded.")
    }

    /// SSL Proxying for every domain this app opens, now and later.
    func decode(app client: Client) {
        certificates.decode(app: client)
        show("SSL Proxying is on for \(client.listName). Repeat the requests in the app to see them decoded.")
    }

    func stopDecoding(host: String) {
        certificates.stopDecoding(host: host)
        show("Stopped decoding \(host).")
    }

    func isDecoding(app client: Client) -> Bool {
        certificates.isDecoding(app: client)
    }

    func stopDecoding(app client: Client) {
        certificates.stopDecoding(app: client)
        show("SSL Proxying is off for \(client.listName). Hosts in the Include list are still decoded.")
    }

    /// The host is decoded, but not because of an exact entry in the Include list (an app, a wildcard or
    /// "all domains"): excluding it is the way to stop.
    func isDecodedWithoutExactEntry(_ host: String, client: Client?) -> Bool {
        certificates.policy.shouldDecode(host: host, client: client) && !isDecodedByList(host)
    }

    func exclude(host: String) {
        certificates.exclude(host: host)
        show("\(host) is excluded from SSL Proxying. Repeat the request to connect without decoding.")
    }

    /// Hosts this client talked to that aren't decoded yet (excluded ones skipped).
    func undecodedHosts(of client: String) -> [String] {
        let store = model.capture.store
        var hosts: [String] = []
        var seen = Set<String>()
        for meta in store.meta where meta.client == client && seen.insert(meta.host).inserted {
            if canDecode(meta.host) { hosts.append(meta.host) }
        }
        return hosts
    }

    func decodeAll(from client: String) {
        let hosts = undecodedHosts(of: client)
        guard !hosts.isEmpty else { return }
        var policy = certificates.policy
        policy.hosts.append(contentsOf: hosts.filter { host in !policy.hosts.contains(host) })
        certificates.policy = policy
        show("Decoding HTTPS for \(hosts.count) \(hosts.count == 1 ? "domain" : "domains") of \(client). Repeat the requests in the app to see them decoded.")
    }

    func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    func dismissNotice() {
        noticeTask?.cancel()
        notice = nil
    }

    func createMapLocal(from exchange: Exchange) {
        let (rule, content) = RuleDrafts.mapLocal(from: exchange)
        create(rule, content: content)
    }

    func createScript(from exchange: Exchange) {
        let (rule, content) = RuleDrafts.script(from: exchange)
        create(rule, content: content)
    }

    /// A new Map Local rule with example values, opened in the Rules window.
    /// A blank Map Local rule, created off: an example pattern must not start rewriting traffic.
    func createBlankMapLocal() {
        var (rule, content) = RuleDrafts.blank(.mapLocal)
        rule.enabled = false
        create(rule, content: content)
    }

    private func create(_ rule: Rule, content: String?) {
        let rules = model.rules
        guard let folderID = rules.defaultFolderID(),
              let created = rules.createRule(rule, inFolder: folderID, content: content) else {
            errorMessage = rules.failure ?? "Couldn't create the rule."
            return
        }
        // A kind filter or search left in the Rules window could hide the new rule.
        RulesNavigation.shared.kindFilter = nil
        RulesNavigation.shared.searchText = ""
        router.selectedRuleID = created.id
        openWindow?(id: WindowID.rules)
    }

    func menu(for exchange: Exchange) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem("Copy URL") { [self] in copyURL(exchange) })
        menu.addItem(ClosureMenuItem("Copy as cURL", enabled: exchange.kind == .http) { [self] in copyCurl(exchange) })
        menu.addItem(ClosureMenuItem("Copy Response Body", enabled: exchange.responseBody.totalSize > 0) { [self] in copyResponseBody(exchange) })
        menu.addItem(.separator())
        let host = exchange.host.lowercased()
        if pins.isPinned(host) {
            menu.addItem(ClosureMenuItem("Unpin \(host)") { [self] in pins.unpin(host) })
        } else {
            menu.addItem(ClosureMenuItem("Pin \(host)") { [self] in pins.pin(host) })
        }
        if let app = exchange.client?.displayName {
            menu.addItem(ClosureMenuItem("\(pins.isPinned(app: app) ? "Unpin" : "Pin") \(clientListName(app))") { [self] in pins.toggle(app: app) })
        }
        if isDecodedByList(host) {
            menu.addItem(ClosureMenuItem("Stop Decoding \(host)") { [self] in stopDecoding(host: host) })
        } else if canDecode(host) {
            menu.addItem(ClosureMenuItem("Decode HTTPS for \(host)") { [self] in decode(host: host) })
        }
        if let client = exchange.client?.displayName, !undecodedHosts(of: client).isEmpty {
            menu.addItem(ClosureMenuItem("Decode All HTTPS from \(client)") { [self] in decodeAll(from: client) })
        }
        menu.addItem(.separator())
        let isHTTP = exchange.kind == .http
        menu.addItem(ClosureMenuItem("Map Local from This Response…", enabled: isHTTP && exchange.statusCode != nil) { [self] in
            createMapLocal(from: exchange)
        })
        menu.addItem(ClosureMenuItem("Script from This Request…", enabled: isHTTP) { [self] in createScript(from: exchange) })
        return menu
    }
}

enum WindowID {
    static let main = "main"
    static let scriptingHelp = "scripting-help"
    static let rules = "rules"
}
