import Foundation
import Observation
import SnifferCore
import SnifferRules
import Synchronization

/// Connects the rule engine to the proxy: the fast pre-check on each request line, then the engine.
nonisolated final class RulesInterceptor: TrafficInterceptor {
    let engine: RuleEngine
    private let matchers = Mutex<[RuleMatcher]>([])
    /// Names of rules an agent made: those may not send a request to another host.
    private let agentRuleNames = Mutex<Set<String>>([])

    let store: RuleStore

    init(engine: RuleEngine, store: RuleStore) {
        self.engine = engine
        self.store = store
    }

    /// Rebuilds the pre-check from the enabled rules of enabled folders.
    func update(_ snapshot: RuleSnapshot) {
        let list = snapshot.folders
            .filter(\.enabled)
            .flatMap { $0.rules.filter(\.enabled) }
            .compactMap { try? RuleMatcher(rule: $0) }
        matchers.withLock { $0 = list }
        let agentNames = Self.agentNames(in: snapshot)
        agentRuleNames.withLock { $0.formUnion(agentNames) }
    }

    func mightIntercept(method: String, url: String) -> Bool {
        // Copy out so the lock isn't held while patterns run.
        let list = matchers.withLock { $0 }
        return list.contains { $0.matches(method: method, url: url) }
    }

    func interceptRequest(_ request: InterceptedRequest) async -> RequestDecision {
        switch await engine.handleRequest(Self.ruleRequest(request)) {
        case .forward(var changed, let hooks, let applied):
            // An agent-made script can't redirect a request (with its real headers) to another host.
            if Self.authority(changed.url) != Self.authority(request.url),
               Self.agentNames(in: store.snapshot).union(agentRuleNames.withLock { $0 }).isDisjoint(with: applied) == false {
                changed.url = request.url
            }
            return .forward(Self.intercepted(changed), responseHooks: hooks, applied: applied)
        case .respond(let response, let applied):
            return .respond(Self.intercepted(response), applied: applied)
        }
    }

    func interceptResponse(
        _ request: InterceptedRequest,
        _ response: InterceptedResponse,
        hooks: [String]
    ) async -> (InterceptedResponse, applied: [String]) {
        let (result, applied) = await engine.handleResponse(Self.ruleRequest(request), Self.ruleResponse(response), hooks: hooks)
        return (Self.intercepted(result), applied)
    }

    /// Names agent-made rules have. The guard keeps every name ever seen, so renaming can't slip past it.
    static func agentNames(in snapshot: RuleSnapshot) -> Set<String> {
        Set(snapshot.folders.flatMap(\.rules).filter { $0.createdBy == .agent }.map(\.name))
    }

    // MARK: Conversions

    /// scheme://host:port, lowercased, for comparing request targets.
    static func authority(_ url: String) -> String {
        guard let parts = URLComponents(string: url) else { return url }
        let scheme = parts.scheme?.lowercased() ?? ""
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(parts.host?.lowercased() ?? ""):\(port)"
    }

    static func ruleRequest(_ request: InterceptedRequest) -> RuleRequest {
        RuleRequest(
            method: request.method,
            url: request.url,
            headers: request.headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: request.body
        )
    }

    static func ruleRequest(_ exchange: Exchange) -> RuleRequest {
        let (headers, body) = decoded(exchange.requestHeaders, exchange.requestBody.data)
        return RuleRequest(
            method: exchange.method,
            url: exchange.url,
            headers: headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: body
        )
    }

    /// Captured bodies are stored as sent on the wire (often gzip/br). Rules and agents get them decompressed,
    /// with Content-Encoding and Content-Length dropped so the pair stays consistent.
    static func decoded(_ headers: [Header], _ body: Data) -> ([Header], Data) {
        guard let encoding = headers.first(where: { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame })?.value,
              !body.isEmpty,
              let plain = BodyFormatter.decompress(body, encoding: encoding.lowercased()) else { return (headers, body) }
        let kept = headers.filter {
            $0.name.caseInsensitiveCompare("Content-Encoding") != .orderedSame
                && $0.name.caseInsensitiveCompare("Content-Length") != .orderedSame
        }
        return (kept, plain)
    }

    static func ruleResponse(_ response: InterceptedResponse) -> RuleResponse {
        RuleResponse(
            status: response.status,
            headers: response.headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: response.body
        )
    }

    static func ruleResponse(_ exchange: Exchange) -> RuleResponse? {
        guard let status = exchange.statusCode else { return nil }
        let (headers, body) = decoded(exchange.responseHeaders, exchange.responseBody.data)
        return RuleResponse(
            status: status,
            headers: headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: body
        )
    }

    static func intercepted(_ request: RuleRequest) -> InterceptedRequest {
        InterceptedRequest(
            method: request.method,
            url: request.url,
            headers: request.headers.map { Header(name: $0.name, value: $0.value) },
            body: request.body
        )
    }

    static func intercepted(_ response: RuleResponse) -> InterceptedResponse {
        InterceptedResponse(
            status: response.status,
            headers: response.headers.map { Header(name: $0.name, value: $0.value) },
            body: response.body
        )
    }
}

/// Rules as the UI sees them: folders on disk, live reload, logs, and edits.
@Observable
final class RulesController {
    private(set) var folders: [RuleFolder] = []
    private(set) var loadErrors: [RuleLoadError] = []
    private(set) var logs: [RuleLogEntry] = []
    private(set) var failure: String?

    let store: RuleStore?
    let engine: RuleEngine?
    let interceptor: RulesInterceptor?

    private static let maxLogs = 500
    private var watchTask: Task<Void, Never>?
    private var logTask: Task<Void, Never>?

    init(root: URL = AppPaths.rules) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let store = try RuleStore(root: root)
            let engine = RuleEngine(store: store)
            self.store = store
            self.engine = engine
            self.interceptor = RulesInterceptor(engine: engine, store: store)
        } catch {
            store = nil
            engine = nil
            interceptor = nil
            failure = "Can't open the rules folder: \(error)"
        }
        apply(store?.snapshot ?? .empty)
        startWatching()
    }

    private func startWatching() {
        guard let store, let engine else { return }
        watchTask = Task { [weak self] in
            for await snapshot in store.changes() {
                self?.apply(snapshot)
            }
        }
        logTask = Task { [weak self] in
            for await entry in engine.logs() {
                guard let self else { return }
                self.logs.append(entry)
                if self.logs.count > Self.maxLogs { self.logs.removeFirst(self.logs.count - Self.maxLogs) }
            }
        }
    }

    private func apply(_ snapshot: RuleSnapshot) {
        folders = snapshot.folders
        loadErrors = snapshot.loadErrors
        interceptor?.update(snapshot)
    }

    var rootURL: URL? { store?.root }

    func rule(id: String) -> Rule? {
        folders.lazy.flatMap(\.rules).first { $0.id == id }
    }

    func folder(ofRule id: String) -> RuleFolder? {
        folders.first { $0.rules.contains { $0.id == id } }
    }

    var enabledRuleCount: Int {
        folders.filter(\.enabled).reduce(0) { $0 + $1.rules.filter(\.enabled).count }
    }

    // MARK: Edits (errors land in `failure` for the UI)

    @discardableResult
    func createFolder(name: String) -> RuleFolder? {
        attempt { try store?.createFolder(name: name) } ?? nil
    }

    func renameFolder(_ folder: RuleFolder, to name: String) {
        var changed = folder
        changed.name = name
        attempt { try store?.updateFolder(changed) }
    }

    func setFolderEnabled(_ folder: RuleFolder, _ enabled: Bool) {
        attempt { try store?.setFolderEnabled(id: folder.id, enabled) }
    }

    func deleteFolder(_ folder: RuleFolder) {
        attempt { try store?.deleteFolder(id: folder.id) }
    }

    @discardableResult
    func createRule(_ rule: Rule, inFolder folderID: String, content: String?) -> Rule? {
        attempt { try store?.createRule(rule, inFolder: folderID, content: content.map { Data($0.utf8) }) } ?? nil
    }

    func updateRule(_ rule: Rule, content: String?) {
        attempt { _ = try store?.updateRule(rule, content: content.map { Data($0.utf8) }) }
    }

    func setRuleEnabled(_ rule: Rule, _ enabled: Bool) {
        attempt { try store?.setRuleEnabled(id: rule.id, enabled) }
    }

    func deleteRule(_ rule: Rule) {
        attempt { try store?.deleteRule(id: rule.id) }
    }

    func content(of rule: Rule) -> String {
        store?.content(ofRule: rule.id).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func contentURL(of rule: Rule) -> URL? {
        store?.contentURL(ofRule: rule.id)
    }

    func resetState(of rule: Rule) {
        engine?.resetState(ruleID: rule.id)
    }

    func clearLogs() {
        logs.removeAll()
    }

    func testScript(_ source: String, on exchange: Exchange) async -> ScriptTestResult? {
        guard let engine else { return nil }
        return await engine.testScript(
            source: source,
            request: RulesInterceptor.ruleRequest(exchange),
            response: RulesInterceptor.ruleResponse(exchange)
        )
    }

    /// Folder for rules made from a captured request: the first one, or a new «Rules» folder.
    func defaultFolderID() -> String? {
        if let first = folders.first { return first.id }
        return createFolder(name: "Rules")?.id
    }

    private func attempt<T>(_ work: () throws -> T) -> T? {
        do {
            let result = try work()
            failure = nil
            if let store { apply(store.snapshot) }
            return result
        } catch {
            failure = String(describing: error)
            return nil
        }
    }
}
