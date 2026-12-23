import Foundation
import SnifferCore
import SnifferRules
import Synchronization

/// Connects the rule engine to the proxy: the fast pre-check on each request line, then the engine.
nonisolated final class RulesInterceptor: TrafficInterceptor {
    let engine: RuleEngine
    private let matchers = Mutex<[RuleMatcher]>([])

    let store: RuleStore

    init(engine: RuleEngine, store: RuleStore) {
        self.engine = engine
        self.store = store
    }

    /// Rebuilds the pre-check from the enabled rules of enabled folders.
    func update(_ snapshot: RuleSnapshot) {
        let list = snapshot.folders
            .filter(\.enabled)
            .flatMap { $0.rules.filter { $0.enabled && !$0.needsReview } }
            .compactMap { try? RuleMatcher(rule: $0) }
        matchers.withLock { $0 = list }
    }

    func mightIntercept(method: String, url: String) -> Bool {
        // Copy out so the lock isn't held while patterns run.
        let list = matchers.withLock { $0 }
        return list.contains { $0.matches(method: method, url: url) }
    }

    func interceptRequest(_ request: InterceptedRequest) async -> RequestDecision {
        switch await engine.handleRequest(Self.ruleRequest(request)) {
        case .forward(let changed, let hooks, let applied):
            // Agent-made scripts can't send a request to another server: the engine keeps their target.
            return .forward(Self.intercepted(changed), responseHooks: hooks, applied: applied)
        case .respond(let response, let applied):
            return .respond(Self.intercepted(response), applied: applied)
        case .drop(let applied):
            return .drop(applied: applied)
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

    // MARK: Conversions

    static func ruleRequest(_ request: InterceptedRequest) -> RuleRequest {
        RuleRequest(
            method: request.method,
            url: request.url,
            headers: request.headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: request.body
        )
    }

    static func ruleResponse(_ response: InterceptedResponse) -> RuleResponse {
        RuleResponse(
            status: response.status,
            headers: response.headers.map { RuleHeader(name: $0.name, value: $0.value) },
            body: response.body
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
