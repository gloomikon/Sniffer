import Foundation
import Synchronization

/// Applies the store's enabled rules to traffic. Safe to call from any thread / task.
///
/// Evaluation order: folders by `order`, rules by `order`, enabled only (a disabled folder
/// disables its rules). Rules are evaluated one by one against the request as rewritten so far:
/// - a script's `onRequest` may rewrite the request (and evaluation continues) or answer it
///   (evaluation stops);
/// - the first matching Map Local answers the request (evaluation stops).
/// Scripts that define `onResponse` are returned in `responseHooks` for `handleResponse`.
/// A failing or timed-out script never blocks traffic: the request passes through unchanged
/// and an error goes to the log.
public final class RuleEngine: Sendable {
    private let snapshotProvider: @Sendable () -> RuleSnapshot
    private let hosts = Mutex<[String: ScriptHost]>([:])
    private let logBroadcaster = Broadcaster<RuleLogEntry>()
    private let onLog: (@Sendable (RuleLogEntry) -> Void)?
    private let scriptTimeLimit: Double

    /// Longest delay a rule may add (map local `delayMs` or script `delay()`).
    public static let maxDelayMs = 120_000

    /// - Parameters:
    ///   - store: source of rules; always reads its latest snapshot.
    ///   - scriptTimeLimit: CPU time limit per script call, in seconds.
    ///   - onLog: optional synchronous log callback (in addition to `logs()`).
    public convenience init(store: RuleStore, scriptTimeLimit: Double = 1.0, onLog: (@Sendable (RuleLogEntry) -> Void)? = nil) {
        self.init(snapshotProvider: { store.snapshot }, scriptTimeLimit: scriptTimeLimit, onLog: onLog)
    }

    init(snapshotProvider: @escaping @Sendable () -> RuleSnapshot, scriptTimeLimit: Double = 1.0, onLog: (@Sendable (RuleLogEntry) -> Void)? = nil) {
        self.snapshotProvider = snapshotProvider
        self.scriptTimeLimit = scriptTimeLimit
        self.onLog = onLog
    }

    deinit {
        logBroadcaster.finish()
    }

    /// `true` when JavaScriptCore's per-call execution time limit could be installed.
    /// When `false`, a runaway script is abandoned after max(3 × limit, limit + 2 s) but keeps one thread busy.
    public static var executionTimeLimitAvailable: Bool { ScriptTimeLimit.isAvailable }

    /// Script `console.*` output and rule errors. Each call returns a new subscriber stream.
    public func logs() -> AsyncStream<RuleLogEntry> {
        logBroadcaster.stream(bufferingNewest: 1000)
    }

    // MARK: Requests

    public func handleRequest(_ request: RuleRequest) async -> RequestOutcome {
        let snapshot = snapshotProvider()
        var request = request
        var applied: [String] = []
        var hooks: [String] = []

        for active in snapshot.active where active.matcher.matches(request) {
            let rule = active.rule
            switch rule.kind {
            case .mapLocal:
                let response = mapLocalResponse(active)
                await sleep(ms: active.rule.mapLocal?.delayMs ?? 0)
                return .respond(response, applied: applied + [rule.name])

            case .script:
                guard let host = host(for: active) else { continue }
                let (loaded, loadError) = await host.loadHooks()
                guard let loaded else {
                    emit(rule, .error, loadError ?? "Script failed to load")
                    continue
                }
                if loaded.onRequest {
                    let run = await host.runRequest(request)
                    if let error = run.error { emit(rule, .error, error) }
                    await sleep(ms: run.delayMs)
                    switch run.value {
                    case .respond(let response):
                        return .respond(response, applied: applied + [rule.name])
                    case .forward(let rewritten):
                        if rewritten != request || run.delayMs > 0 {
                            applied.append(rule.name)
                            request = rewritten
                        }
                    case nil:
                        break
                    }
                }
                if loaded.onResponse { hooks.append(rule.id) }
            }
        }
        return .forward(request, responseHooks: hooks, applied: applied)
    }

    /// Runs `onResponse` of the given rules in order. `request` is the request as forwarded.
    public func handleResponse(_ request: RuleRequest, _ response: RuleResponse, hooks: [String]) async -> (RuleResponse, applied: [String]) {
        guard !hooks.isEmpty else { return (response, []) }
        let snapshot = snapshotProvider()
        var response = response
        var applied: [String] = []
        for id in hooks {
            // Rules switched off or deleted since the request went out are skipped.
            guard let active = snapshot.activeByID[id], active.rule.kind == .script,
                  let host = host(for: active) else { continue }
            let (loaded, loadError) = await host.loadHooks()
            guard let loaded else {
                emit(active.rule, .error, loadError ?? "Script failed to load")
                continue
            }
            guard loaded.onResponse else { continue }
            let run = await host.runResponse(request, response)
            if let error = run.error { emit(active.rule, .error, error) }
            await sleep(ms: run.delayMs)
            if let rewritten = run.value, rewritten != response || run.delayMs > 0 {
                applied.append(active.rule.name)
                response = rewritten
            }
        }
        return (response, applied)
    }

    // MARK: Tools

    /// Runs a script in a fresh context with empty state, without touching live rules.
    /// `onResponse` runs only when `response` is given and `onRequest` did not answer.
    /// Delays are reported in `delayMs`, not slept.
    public func testScript(source: String, request: RuleRequest, response: RuleResponse?) async -> ScriptTestResult {
        let collected = Mutex<[RuleLogEntry]>([])
        let host = ScriptHost(
            ruleID: "test",
            ruleName: "Test",
            source: source,
            fileName: "test.js",
            timeLimit: scriptTimeLimit,
            log: { entry in collected.withLock { $0.append(entry) } }
        )
        var result = ScriptTestResult(
            definesOnRequest: false, definesOnResponse: false,
            requestOutcome: nil, response: nil, logs: [], error: nil, delayMs: 0
        )
        let (loaded, loadError) = await host.loadHooks()
        guard let loaded else {
            result.error = loadError ?? "Script failed to load"
            result.logs = collected.withLock { $0 }
            return result
        }
        result.definesOnRequest = loaded.onRequest
        result.definesOnResponse = loaded.onResponse

        var forwarded = request
        var answered = false
        if loaded.onRequest {
            let run = await host.runRequest(request)
            result.delayMs += run.delayMs
            result.error = run.error
            switch run.value {
            case .respond(let r):
                result.requestOutcome = .respond(r)
                answered = true
            case .forward(let r):
                result.requestOutcome = .forward(r)
                forwarded = r
            case nil:
                break
            }
        }
        if loaded.onResponse, let response, !answered {
            let run = await host.runResponse(forwarded, response)
            result.delayMs += run.delayMs
            if result.error == nil { result.error = run.error }
            result.response = run.value
        }
        result.logs = collected.withLock { $0 }
        return result
    }

    /// Clears `ctx.state` of a script rule (the app's reset button).
    public func resetState(ruleID: String) {
        let host = hosts.withLock { $0[ruleID] }
        host?.resetState()
    }

    // MARK: Internals

    private func host(for active: ActiveRule) -> ScriptHost? {
        let rule = active.rule
        guard let source = active.scriptSource else {
            emit(rule, .error, "Script file missing: \(rule.script?.file ?? "?")")
            return nil
        }
        return hosts.withLock { hosts -> ScriptHost in
            if let existing = hosts[rule.id], existing.source == source, existing.ruleName == rule.name, !existing.isPoisoned {
                return existing
            }
            // New rule, edited source or a stuck context: start a new context, keep ctx.state.
            let previous = hosts[rule.id]
            let host = ScriptHost(
                ruleID: rule.id,
                ruleName: rule.name,
                source: source,
                fileName: active.contentURL?.path ?? (rule.script?.file ?? "script.js"),
                initialState: previous?.currentState ?? "{}",
                timeLimit: scriptTimeLimit,
                log: { [weak self] entry in self?.publish(entry) }
            )
            hosts[rule.id] = host
            // Drop hosts of rules that no longer exist.
            let live = Set(snapshotProvider().activeByID.keys)
            for key in hosts.keys where !live.contains(key) && key != rule.id {
                hosts.removeValue(forKey: key)
            }
            return host
        }
    }

    private func mapLocalResponse(_ active: ActiveRule) -> RuleResponse {
        let config = active.rule.mapLocal ?? MapLocalConfig()
        var body = Data()
        if let file = config.bodyFile {
            if let url = active.contentURL, let data = try? Data(contentsOf: url) {
                body = data
            } else {
                emit(active.rule, .error, "Body file missing: \(file); answering with an empty body")
            }
        }
        return RuleResponse(status: config.status, headers: config.headers, body: body)
    }

    private func sleep(ms: Int) async {
        let capped = min(max(ms, 0), Self.maxDelayMs)
        guard capped > 0 else { return }
        try? await Task.sleep(for: .milliseconds(capped))
    }

    private func emit(_ rule: Rule, _ level: RuleLogLevel, _ message: String) {
        publish(RuleLogEntry(ruleID: rule.id, ruleName: rule.name, level: level, message: message))
    }

    private func publish(_ entry: RuleLogEntry) {
        onLog?(entry)
        logBroadcaster.yield(entry)
    }
}
