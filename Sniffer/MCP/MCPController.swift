import Foundation
import Observation
import SnifferControl
import SnifferCore
import SnifferRules

/// Runs the control socket that `sniffer-mcp` talks to, only while the owner has MCP turned on.
@Observable
final class MCPController {
    private(set) var isRunning = false
    private(set) var failure: String?
    private var server: ControlServer?

    func apply(enabled: Bool, bridge: MCPBridge) {
        if enabled, server == nil {
            let server = ControlServer(socketPath: AppPaths.support.appendingPathComponent("control/control.sock").path, handler: AppControlHandler(bridge: bridge))
            do {
                try server.start()
                self.server = server
                failure = nil
            } catch {
                failure = "Can't start the MCP socket: \(error)"
            }
        } else if !enabled, let server {
            server.stop()
            self.server = nil
        }
        if !enabled { failure = nil }
        isRunning = server != nil
    }

    func stop() {
        server?.stop()
        server = nil
        isRunning = false
    }
}

/// Main-actor view of the app state for control requests: copies values out, applies the owner's policy.
@MainActor
final class MCPBridge {
    private let store: TrafficStore
    private let rules: RulesController
    private let settings: AppSettings

    init(store: TrafficStore, rules: RulesController, settings: AppSettings) {
        self.store = store
        self.rules = rules
        self.settings = settings
    }

    /// nil when the owner chose to reveal secrets.
    var masker: SecretMasker? {
        guard !settings.mcpRevealSecrets else { return nil }
        return SecretMasker(masksIPAddresses: settings.mcpMaskIPAddresses, masksPathTokens: settings.mcpMaskPathTokens)
    }
    var agentMayEnableRules: Bool { settings.agentMayEnableRules }
    var ruleStore: RuleStore? { rules.store }
    var engine: RuleEngine? { rules.engine }

    /// Newest first.
    func exchanges() -> [Exchange] {
        store.exchanges.reversed()
    }

    func exchange(id: Int) -> Exchange? {
        store.exchange(id: id)
    }

    /// Every name an agent rule has had this session: renaming or deleting the rule must not unmask
    /// requests it touched under an older name.
    private var agentRuleNamesSeen: Set<String> = []

    func touchedByAgentRule(_ exchange: Exchange) -> Bool {
        if let snapshot = rules.store?.snapshot {
            agentRuleNamesSeen.formUnion(snapshot.folders.flatMap(\.rules).filter { $0.createdBy == .agent }.map(\.name))
        }
        guard !exchange.appliedRules.isEmpty else { return false }
        return !agentRuleNamesSeen.isDisjoint(with: exchange.appliedRules)
    }

    /// Call when an agent creates or renames a rule, so the name is remembered before any request uses it.
    func rememberAgentRuleName(_ name: String) {
        agentRuleNamesSeen.insert(name)
    }
}

/// The control methods. Called concurrently off the main actor; the agent is untrusted
/// (see `ControlHandler` for the contract this follows).
nonisolated struct AppControlHandler: ControlHandler {
    let bridge: MCPBridge

    func handle(method: String, params: JSONValue) async throws -> JSONValue {
        guard let known = ControlMethod(rawValue: method) else { throw ControlError.methodNotFound(method) }
        let masker = await bridge.masker
        switch known {
        case .listRequests:
            let p: ListRequestsParams = try decode(params)
            let all = await bridge.exchanges()
            let summaries = all.lazy
                .filter { Self.matches($0, p, masker: masker) }
                .prefix(p.limit)
                .map { Self.summary($0) }
                .map { masker?.mask($0) ?? $0 }
            return try JSONValue(encoding: Array(summaries))

        case .getRequest:
            let p: GetRequestParams = try decode(params)
            guard let exchange = await bridge.exchange(id: try Self.exchangeID(p.id)) else {
                throw ControlError.notFound("No captured request \(p.id).")
            }
            var detail = Self.detail(exchange, includeBodies: p.includeBodies, maxBodyBytes: p.maxBodyBytes, masker: masker)
            if let masker {
                detail = masker.mask(detail)
                // An agent script saw real values and could have copied them into unmasked fields.
                if await bridge.touchedByAgentRule(exchange) {
                    detail.requestHeaders = []
                    detail.requestBody = nil
                    detail.responseHeaders = nil
                    detail.responseBody = nil
                    detail.error = "Headers and bodies withheld: an agent-made rule changed this request. The owner can see it in Sniffer."
                }
            }
            return try JSONValue(encoding: detail)

        case .listRules:
            return try JSONValue(encoding: try await listing(masker: masker))

        case .createMapLocal:
            let p: CreateMapLocalParams = try decode(params)
            try Self.rejectMasked([p.name, p.pattern, p.body] + p.headers.map(\.value))
            let store = try await ruleStore()
            let folderID = try Self.folderID(named: p.folder, in: store)
            let rule = Rule(
                name: p.name, enabled: false, kind: .mapLocal, method: p.method, pattern: p.pattern,
                patternKind: Self.patternKind(p.patternKind), createdBy: .agent,
                mapLocal: MapLocalConfig(status: p.status, headers: p.headers.map { RuleHeader(name: $0.name, value: $0.value) })
            )
            let created = try store.createRule(rule, inFolder: folderID, content: Data(p.body.utf8))
            return try JSONValue(encoding: try ruleDTO(created.id, store: store, masker: masker))

        case .createScript:
            let p: CreateScriptParams = try decode(params)
            try Self.rejectMasked([p.name, p.pattern, p.source])
            let store = try await ruleStore()
            let folderID = try Self.folderID(named: p.folder, in: store)
            let rule = Rule(
                name: p.name, enabled: false, kind: .script, method: p.method, pattern: p.pattern,
                patternKind: Self.patternKind(p.patternKind), createdBy: .agent
            )
            let created = try store.createRule(rule, inFolder: folderID, content: Data(p.source.utf8))
            return try JSONValue(encoding: try ruleDTO(created.id, store: store, masker: masker))

        case .updateRule:
            let p: UpdateRuleParams = try decode(params)
            // Keep the old name: requests the rule touched still carry it after a rename.
            if let old = try? await ruleStore().snapshot.rule(id: p.id), old.createdBy == .agent {
                await bridge.rememberAgentRuleName(old.name)
            }
            return try JSONValue(encoding: try await update(p, masker: masker))

        case .deleteRule:
            let p: RuleIDParams = try decode(params)
            let store = try await ruleStore()
            let rule = try Self.agentRule(p.id, in: store)
            await bridge.rememberAgentRuleName(rule.name)
            try store.deleteRule(id: rule.id)
            return try JSONValue(encoding: DeleteRuleResult(deleted: true))

        case .toggleRule:
            let p: ToggleRuleParams = try decode(params)
            let store = try await ruleStore()
            if let rule = store.snapshot.rule(id: p.id), rule.needsReview {
                throw ControlError.refused("\"\(rule.name)\" was imported from an archive and waits for the owner's review in Sniffer's Rules window.")
            }
            // Owner rules are read-only to agents, switching them off included.
            let rule = try Self.agentRule(p.id, in: store)
            if p.enabled, await !bridge.agentMayEnableRules {
                throw ControlError.refused("The owner hasn't allowed agents to enable rules. Ask them to turn \"\(rule.name)\" on in Sniffer's Rules window.")
            }
            try store.setRuleEnabled(id: p.id, p.enabled)
            return try JSONValue(encoding: try ruleDTO(p.id, store: store, masker: masker))

        case .testScript:
            let p: TestScriptParams = try decode(params)
            guard let engine = await bridge.engine else { throw ControlError.internalError("Rules are unavailable.") }
            guard let exchange = await bridge.exchange(id: try Self.exchangeID(p.requestId)) else {
                throw ControlError.notFound("No captured request \(p.requestId).")
            }
            var request = RulesInterceptor.ruleRequest(exchange)
            var response = RulesInterceptor.ruleResponse(exchange)
            if let masker {
                // The script must never see (and echo back) the real secrets.
                request = Self.masked(request, masker)
                response = response.map { Self.masked($0, masker) }
            }
            let result = await engine.testScript(source: p.source, request: request, response: response)
            let dto = Self.testResult(result, masker: masker)
            return try JSONValue(encoding: masker?.mask(dto) ?? dto)

        case .getScriptAPI:
            return try JSONValue(encoding: ScriptAPIDoc(text: Self.scriptAPIText))
        }
    }

    // MARK: Rules

    private func ruleStore() async throws -> RuleStore {
        guard let store = await bridge.ruleStore else { throw ControlError.internalError("Rules are unavailable.") }
        return store
    }

    private func listing(masker: SecretMasker?) async throws -> RulesListing {
        let store = try await ruleStore()
        let snapshot = store.snapshot
        let folders = snapshot.folders.map { RuleFolderDTO(name: $0.name, enabled: $0.enabled, ruleCount: $0.rules.count) }
        let rules = snapshot.folders.flatMap { folder in
            folder.rules.map { Self.dto($0, folder: folder, store: store, masker: masker) }
        }
        return RulesListing(folders: folders, rules: rules, agentMayEnableRules: await bridge.agentMayEnableRules)
    }

    private func ruleDTO(_ id: String, store: RuleStore, masker: SecretMasker?) throws -> RuleDTO {
        let snapshot = store.snapshot
        guard let rule = snapshot.rule(id: id), let folderID = snapshot.folderID(ofRule: id),
              let folder = snapshot.folder(id: folderID) else { throw ControlError.notFound("No rule \(id).") }
        return Self.dto(rule, folder: folder, store: store, masker: masker)
    }

    private func update(_ p: UpdateRuleParams, masker: SecretMasker?) async throws -> RuleDTO {
        let store = try await ruleStore()
        var rule = try Self.agentRule(p.id, in: store)
        try Self.rejectMasked([p.name, p.pattern, p.body, p.source].compactMap { $0 } + (p.headers ?? []).map(\.value))
        var content: Data?
        var behaviourChanged = false
        if let name = p.name, name != rule.name { rule.name = name; behaviourChanged = true }
        if let pattern = p.pattern { rule.pattern = pattern; behaviourChanged = true }
        if let kind = p.patternKind { rule.patternKind = Self.patternKind(kind); behaviourChanged = true }
        if let method = p.method { rule.method = method.isEmpty ? nil : method; behaviourChanged = true }
        switch rule.kind {
        case .mapLocal:
            if p.source != nil { throw ControlError.invalidParams("\"source\" is for script rules; this is a Map Local rule.") }
            var config = rule.mapLocal ?? MapLocalConfig()
            if let status = p.status { config.status = status; behaviourChanged = true }
            if let headers = p.headers {
                config.headers = headers.map { RuleHeader(name: $0.name, value: $0.value) }
                behaviourChanged = true
            }
            rule.mapLocal = config
            if let body = p.body { content = Data(body.utf8); behaviourChanged = true }
        case .script:
            if p.status != nil || p.headers != nil || p.body != nil {
                throw ControlError.invalidParams("\"status\", \"headers\" and \"body\" are for Map Local rules; change the script source instead.")
            }
            if let source = p.source { content = Data(source.utf8); behaviourChanged = true }
        case .mapRemote, .block:
            throw ControlError.refused("Agents can't change \(rule.kind.title) rules; ask the owner to edit \"\(rule.name)\" in Sniffer.")
        }
        if behaviourChanged, rule.enabled, await !bridge.agentMayEnableRules {
            rule.enabled = false
        }
        if let folderName = p.folder, store.snapshot.folderID(ofRule: rule.id).flatMap({ store.snapshot.folder(id: $0)?.name }) != folderName {
            // Moving between folders = create in the new one, delete the old.
            let target = try Self.folderID(named: folderName, in: store)
            let data = content ?? store.content(ofRule: rule.id)
            var moved = rule
            moved.id = UUID().uuidString
            if await !bridge.agentMayEnableRules { moved.enabled = false }
            moved.mapLocal?.bodyFile = nil
            moved.script = nil
            let created = try store.createRule(moved, inFolder: target, content: data)
            try store.deleteRule(id: rule.id)
            return try ruleDTO(created.id, store: store, masker: masker)
        }
        _ = try store.updateRule(rule, content: content)
        return try ruleDTO(rule.id, store: store, masker: masker)
    }

    /// The agent may only change rules it made.
    private static func agentRule(_ id: String, in store: RuleStore) throws -> Rule {
        guard let rule = store.snapshot.rule(id: id) else { throw ControlError.notFound("No rule \(id).") }
        guard rule.createdBy == .agent else {
            throw ControlError.refused("\"\(rule.name)\" was made by the owner; agents can read it but not change it.")
        }
        guard !rule.needsReview else {
            throw ControlError.refused("\"\(rule.name)\" was imported from an archive and waits for the owner's review.")
        }
        return rule
    }

    /// An existing folder by name (case-insensitive), or a new one.
    private static func folderID(named name: String, in store: RuleStore) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let folder = store.snapshot.folders.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return folder.id
        }
        return try store.createFolder(name: trimmed).id
    }

    private static func rejectMasked(_ values: [String]) throws {
        if values.contains(where: SecretMasker.isMasked) {
            throw ControlError.invalidParams("A value contains a masked placeholder (•••• masked). Real secrets are hidden from agents; ask the owner to fill them in.")
        }
    }

    private static func patternKind(_ kind: SnifferControl.PatternKind) -> SnifferRules.PatternKind {
        switch kind {
        case .wildcard: .wildcard
        case .regex: .regex
        }
    }

    private static func dto(_ rule: Rule, folder: RuleFolder, store: RuleStore, masker: SecretMasker?) -> RuleDTO {
        let content = store.content(ofRule: rule.id).map { String(decoding: $0, as: UTF8.self) } ?? ""
        var dto = RuleDTO(
            id: rule.id,
            folder: folder.name,
            name: rule.name,
            enabled: rule.enabled && folder.enabled,
            kind: Self.kind(rule.kind),
            method: rule.method,
            pattern: rule.pattern,
            patternKind: rule.patternKind == .regex ? .regex : .wildcard,
            createdBy: rule.createdBy == .agent ? .agent : .user
        )
        switch rule.kind {
        case .mapLocal:
            let config = rule.mapLocal ?? MapLocalConfig()
            dto.mapLocal = MapLocalPayload(
                status: config.status,
                headers: config.headers.map { HTTPHeader(name: $0.name, value: $0.value) },
                body: content
            )
        case .script:
            dto.script = ScriptPayload(source: content)
        case .mapRemote:
            let config = rule.mapRemote ?? MapRemoteConfig(destination: "")
            dto.mapRemote = MapRemotePayload(destination: config.destination, preservePath: config.preservePath,
                                             preserveQuery: config.preserveQuery)
        case .block:
            let config = rule.block ?? BlockConfig()
            dto.block = BlockPayload(action: config.action.rawValue, status: config.status)
        }
        if rule.needsReview { dto.awaitingReview = true }
        return masker?.mask(dto) ?? dto
    }

    private static func kind(_ kind: SnifferRules.RuleKind) -> SnifferControl.RuleKind {
        switch kind {
        case .mapLocal: .mapLocal
        case .mapRemote: .mapRemote
        case .block: .block
        case .script: .script
        }
    }

    // MARK: Traffic

    private static func exchangeID(_ raw: String) throws -> Int {
        guard let id = Int(raw) else { throw ControlError.invalidParams("Request ids are numbers, got \"\(raw)\".") }
        return id
    }

    /// With masking on, search and host filters see only the masked values: otherwise probing "token=a",
    /// "token=b"… (or one IP digit at a time) would leak them.
    private static func matches(_ exchange: Exchange, _ p: ListRequestsParams, masker: SecretMasker?) -> Bool {
        let url = masker?.maskURL(exchange.url) ?? exchange.url
        let exchangeHost = masker?.maskHost(exchange.host) ?? exchange.host
        if let host = p.host, !host.isEmpty, !exchangeHost.localizedCaseInsensitiveContains(host) { return false }
        if let app = p.app, !app.isEmpty, !(exchange.client?.displayName.localizedCaseInsensitiveContains(app) ?? false) { return false }
        if let method = p.method, !method.isEmpty, exchange.method.caseInsensitiveCompare(method) != .orderedSame { return false }
        if let search = p.search, !search.isEmpty, !url.localizedCaseInsensitiveContains(search) { return false }
        if p.status != nil, !p.statusMatches(exchange.statusCode) { return false }
        return true
    }

    static func summary(_ exchange: Exchange) -> RequestSummary {
        RequestSummary(
            id: String(exchange.id),
            method: exchange.method,
            url: exchange.url,
            host: exchange.host,
            status: exchange.statusCode,
            durationMs: exchange.duration.map { Int($0 * 1000) },
            size: exchange.statusCode == nil ? nil : exchange.responseBody.totalSize,
            clientApp: exchange.client?.displayName,
            ruleBadges: exchange.appliedRules,
            startedAt: exchange.startedAt
        )
    }

    static func detail(_ exchange: Exchange, includeBodies: Bool, maxBodyBytes: Int, masker: SecretMasker?) -> RequestDetail {
        func headers(_ list: [Header]) -> [HTTPHeader] { list.map { HTTPHeader(name: $0.name, value: $0.value) } }
        func contentType(_ list: [Header]) -> String? {
            list.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
        }
        func body(_ body: Body, _ list: [Header]) -> BodyPayload? {
            guard includeBodies, body.totalSize > 0 else { return nil }
            let (_, data) = RulesInterceptor.decoded(list, body.data)
            return BodyPayload(body: data, contentType: contentType(list), maxBytes: maxBodyBytes, masker: masker)
        }
        var error: String?
        if case .failed(let message) = exchange.state { error = message }
        let hasResponse = exchange.statusCode != nil
        return RequestDetail(
            summary: summary(exchange),
            requestHeaders: headers(exchange.requestHeaders),
            requestBody: body(exchange.requestBody, exchange.requestHeaders),
            responseHeaders: hasResponse ? headers(exchange.responseHeaders) : nil,
            responseBody: hasResponse ? body(exchange.responseBody, exchange.responseHeaders) : nil,
            error: error
        )
    }

    private static func masked(_ request: RuleRequest, _ masker: SecretMasker) -> RuleRequest {
        RuleRequest(
            method: request.method,
            url: masker.maskURL(request.url),
            headers: request.headers.map { RuleHeader(name: $0.name, value: masker.maskHeaderValue(name: $0.name, value: $0.value)) },
            body: maskedBody(request.body, request.headers, masker)
        )
    }

    private static func masked(_ response: RuleResponse, _ masker: SecretMasker) -> RuleResponse {
        RuleResponse(
            status: response.status,
            headers: response.headers.map { RuleHeader(name: $0.name, value: masker.maskHeaderValue(name: $0.name, value: $0.value)) },
            body: maskedBody(response.body, response.headers, masker)
        )
    }

    private static func maskedBody(_ body: Data, _ headers: [RuleHeader], _ masker: SecretMasker) -> Data {
        guard !body.isEmpty else { return body }
        guard let text = String(data: body, encoding: .utf8) else { return Data() }
        let type = headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
        return Data(masker.maskBody(text, contentType: type).utf8)
    }

    private static func testResult(_ result: ScriptTestResult, masker: SecretMasker?) -> TestScriptResult {
        let logs = result.logs.map { "[\($0.level.rawValue)] \($0.message)" }
        func payload(_ response: RuleResponse) -> (Int, [HTTPHeader], BodyPayload) {
            let type = response.headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
            return (
                response.status,
                response.headers.map { HTTPHeader(name: $0.name, value: $0.value) },
                BodyPayload(body: response.body, contentType: type, maxBytes: GetRequestParams.defaultMaxBodyBytes, masker: masker)
            )
        }
        if let error = result.error {
            let timedOut = error.localizedCaseInsensitiveContains("time")
            return TestScriptResult(outcome: timedOut ? .timedOut : .error, logs: logs, error: error)
        }
        if case .respond(let response) = result.requestOutcome {
            let (status, headers, body) = payload(response)
            return TestScriptResult(outcome: .answered, status: status, headers: headers, body: body, logs: logs)
        }
        if let response = result.response {
            let (status, headers, body) = payload(response)
            return TestScriptResult(outcome: .modifiedResponse, status: status, headers: headers, body: body, logs: logs)
        }
        if case .forward = result.requestOutcome, result.definesOnRequest {
            return TestScriptResult(outcome: .modifiedRequest, logs: logs)
        }
        return TestScriptResult(outcome: .unchanged, logs: logs)
    }

    private func decode<T: Decodable>(_ params: JSONValue) throws -> T {
        do {
            return try params.decode(as: T.self)
        } catch {
            throw ControlError.invalidParams("Bad params: \(error)")
        }
    }

    /// SCRIPTING.md, bundled with the app.
    static let scriptAPIText: String = {
        guard let url = Bundle.main.url(forResource: "SCRIPTING", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "Script API docs are missing from this build."
        }
        return text
    }()
}
