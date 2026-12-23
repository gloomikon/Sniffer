import Foundation
import Synchronization

/// Applies the store's enabled rules to traffic. Safe to call from any thread / task.
///
/// Only enabled rules of enabled folders run, never rules waiting for review after an import.
/// Kinds run in a fixed order, and within a kind folders by `order`, then rules by `order`:
/// 1. Block List: the first match answers (403 by default) or drops the connection.
/// 2. Map Local: the first match answers from its file.
/// 3. Scripts: each matching `onRequest` may rewrite the request (evaluation continues; later
///    scripts match against the rewritten request) or answer it (evaluation stops).
/// 4. Map Remote: the first match sends the (possibly script-changed) request to another server.
/// Scripts an agent made (`createdBy == .agent`) may not send a request to another server: when one
/// changes the URL's scheme, host or port, or the `Host` header, both are put back as they were
/// before that script (Map Remote rules, made by the owner, still apply afterwards).
/// Block, Map Local and Map Remote patterns match the request as the client sent it, so they
/// always use the URLs seen in the traffic list.
/// Scripts that define `onResponse` are returned in `responseHooks` for `handleResponse`.
/// A failing or timed-out script never blocks traffic: the request passes through unchanged
/// and an error goes to the log.
public final class RuleEngine: Sendable {
    private let snapshotProvider: @Sendable () -> RuleSnapshot
    /// Per rule ID: the current context (if any) and `ctx.state`, which outlives contexts.
    private let slots = Mutex<[String: ScriptSlot]>([:])
    private let breakers = Mutex<[String: Breaker]>([:])
    /// Problems reported once per key (regex timeouts, scripts unavailable).
    private let reportedOnce = Mutex<Set<String>>([])
    private let bodyReader: BodyFileReader
    private let maxScriptBody: Int
    private let logBroadcaster = Broadcaster<RuleLogEntry>()
    private let onLog: (@Sendable (RuleLogEntry) -> Void)?
    private let scriptTimeLimit: Double
    private let scriptsAllowed: Bool

    private struct ScriptSlot {
        var host: ScriptHost?
        let state: ScriptState
    }

    /// Recent timeouts of one rule; `trippedSource` is set when the rule is switched off.
    private struct Breaker {
        var timeouts: [ContinuousClock.Instant] = []
        var trippedSource: String?
    }

    /// Timeouts within `breakerWindow` that switch a script rule off until its source changes.
    static let breakerThreshold = 3
    static let breakerWindow: Duration = .seconds(60)

    /// Longest delay a rule may add (map local `delayMs` or script `delay()`).
    public static let maxDelayMs = 120_000

    /// - Parameters:
    ///   - store: source of rules; always reads its latest snapshot.
    ///   - scriptTimeLimit: CPU time limit per script call, in seconds.
    ///   - maxScriptBody: messages with a bigger body skip scripts (a warning goes to the log). A script holds
    ///     several copies of a body, which matters where memory is limited.
    ///   - bodyCache: bytes of Map Local files kept in memory.
    ///   - onLog: optional synchronous log callback (in addition to `logs()`).
    public convenience init(
        store: RuleStore,
        scriptTimeLimit: Double = 1.0,
        maxScriptBody: Int = .max,
        bodyCache: Int? = nil,
        onLog: (@Sendable (RuleLogEntry) -> Void)? = nil
    ) {
        self.init(
            snapshotProvider: { store.snapshot }, scriptTimeLimit: scriptTimeLimit,
            maxScriptBody: maxScriptBody, bodyCache: bodyCache, onLog: onLog
        )
    }

    /// - Parameter scriptsAllowed: scripts run only when JavaScriptCore's time limit is available;
    ///   tests may override it.
    init(
        snapshotProvider: @escaping @Sendable () -> RuleSnapshot,
        scriptTimeLimit: Double = 1.0,
        maxScriptBody: Int = .max,
        bodyCache: Int? = nil,
        scriptsAllowed: Bool = ScriptTimeLimit.isAvailable,
        onLog: (@Sendable (RuleLogEntry) -> Void)? = nil
    ) {
        self.snapshotProvider = snapshotProvider
        self.scriptTimeLimit = scriptTimeLimit
        self.maxScriptBody = maxScriptBody
        self.bodyReader = BodyFileReader(maxCacheBytes: bodyCache ?? BodyFileReader.defaultCacheBytes)
        self.scriptsAllowed = scriptsAllowed
        self.onLog = onLog
    }

    deinit {
        logBroadcaster.finish()
    }

    /// `true` when JavaScriptCore's per-call execution time limit could be installed.
    /// When `false`, script rules do not run at all (an error is logged once per rule).
    public static var executionTimeLimitAvailable: Bool { ScriptTimeLimit.isAvailable }

    /// Script `console.*` output and rule errors. Each call returns a new subscriber stream.
    public func logs() -> AsyncStream<RuleLogEntry> {
        logBroadcaster.stream(bufferingNewest: 1000)
    }

    // MARK: Requests

    public func handleRequest(_ request: RuleRequest) async -> RequestOutcome {
        let snapshot = snapshotProvider()
        let original = request
        var request = request
        var applied: [String] = []
        var hooks: [String] = []

        // 1. Block List: the first match answers or drops.
        for active in snapshot.active where active.rule.kind == .block && matches(active, original) {
            let rule = active.rule
            let config = rule.block ?? BlockConfig()
            switch config.action {
            case .drop:
                return .drop(applied: [rule.name])
            case .respond:
                return .respond(Self.blockResponse(rule, status: config.status), applied: [rule.name])
            }
        }

        // 2. Map Local: the first match answers.
        for active in snapshot.active where active.rule.kind == .mapLocal && matches(active, original) {
            let response = mapLocalResponse(active)
            await sleep(ms: active.rule.mapLocal?.delayMs ?? 0)
            return .respond(response, applied: [active.rule.name])
        }

        // 3. Scripts, in order; each sees the request as earlier scripts left it.
        for active in snapshot.active where active.rule.kind == .script && matches(active, request) {
            let rule = active.rule
            guard fitsScript(request.body, rule), let host = host(for: active, in: snapshot) else { continue }
            let load = await host.loadHooks()
            guard let loaded = load.hooks else {
                scriptError(rule, load.error ?? "Script failed to load")
                if load.timedOut { recordTimeout(active) }
                continue
            }
            if loaded.onRequest {
                let run = await host.runRequest(request)
                if let error = run.error { scriptError(rule, error) }
                if run.timedOut { recordTimeout(active) }
                await sleep(ms: run.delayMs)
                switch run.value {
                case .respond(var response):
                    if rule.createdBy == .agent, Self.redirectsElsewhere(response, from: request) {
                        emit(rule, .warning, "Agent-made scripts can't redirect to another server; Location and Refresh were removed")
                        response = Self.withoutRedirect(response)
                    }
                    return .respond(response, applied: applied + [rule.name])
                case .forward(var rewritten):
                    if rule.createdBy == .agent, Self.changesTarget(from: request, to: rewritten) {
                        emit(rule, .warning, "Agent-made scripts can't send requests to another server; the URL's host and the Host header were kept")
                        rewritten = Self.keepingTarget(of: request, in: rewritten)
                    }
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

        // 4. Map Remote: the first rule matching the client's request sends it elsewhere.
        for active in snapshot.active where active.rule.kind == .mapRemote && matches(active, original) {
            guard let config = active.rule.mapRemote else { continue }
            do {
                request = try MapRemote.apply(config, to: request)
                applied.append(active.rule.name)
            } catch {
                emit(active.rule, .error, "\(error); the request goes to its original server")
            }
            break
        }
        return .forward(request, responseHooks: hooks, applied: applied)
    }

    // MARK: Target guard

    /// scheme://host:port, lowercased, for comparing request targets.
    static func authority(_ url: String) -> String {
        guard let parts = URLComponents(string: url) else { return url }
        let scheme = parts.scheme?.lowercased() ?? ""
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(parts.host?.lowercased() ?? ""):\(port)"
    }

    private static func hostHeaders(_ request: RuleRequest) -> [String] {
        request.headers.filter { $0.name.caseInsensitiveCompare("Host") == .orderedSame }.map(\.value)
    }

    /// The URL's authority or the `Host` header differ.
    static func changesTarget(from before: RuleRequest, to after: RuleRequest) -> Bool {
        authority(before.url) != authority(after.url) || hostHeaders(before) != hostHeaders(after)
    }

    private static let redirectHeaderNames = ["location", "refresh", "content-location"]

    static func redirectHeaders(_ response: RuleResponse) -> [RuleHeader] {
        response.headers.filter { redirectHeaderNames.contains($0.name.lowercased()) }
    }

    /// Whether a `Location`/`Refresh` header sends the client to a host other than the request's.
    /// Agent scripts must not use a redirect to carry tokens to another server.
    static func redirectsElsewhere(_ response: RuleResponse, from request: RuleRequest) -> Bool {
        let own = authority(request.url)
        for header in redirectHeaders(response) {
            // Control characters other than tab: browsers strip or mangle them, so don't try to reason about it.
            if header.value.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\t") || $0.value == 0x7F }) { return true }
            // Browsers (WHATWG URL parsing) drop tabs and newlines anywhere and trim C0 and spaces at the ends.
            var value = String(String.UnicodeScalarView(header.value.unicodeScalars.filter { $0 != "\t" }))
                .trimmingCharacters(in: .whitespaces)
            if header.name.lowercased() == "refresh" {
                guard let target = refreshURL(value) else { continue }   // a plain reload of the same page
                value = target
            }
            // Relative references stay on the same server; anything with a scheme or `//` must match.
            if value.hasPrefix("/"), !value.hasPrefix("//"), !value.hasPrefix("/\\") { continue }
            if !value.contains(":"), !value.hasPrefix("//"), !value.contains("\\") { continue }
            let absolute = value.hasPrefix("//") ? "https:" + value : value
            if authority(absolute) != own { return true }
        }
        return false
    }

    /// The URL part of a `Refresh` value, parsed like browsers do: `<delay>[;|,] [url=]<url>`, `url=` optional.
    static func refreshURL(_ value: String) -> String? {
        var rest = Substring(value).drop { $0 == " " }
        rest = rest.drop { $0.isNumber || $0 == "." }
        rest = rest.drop { $0 == " " }
        if rest.first == ";" || rest.first == "," { rest = rest.dropFirst() }
        rest = rest.drop { $0 == " " }
        if rest.lowercased().hasPrefix("url") {
            let afterURL = rest.dropFirst(3).drop { $0 == " " }
            if afterURL.first == "=" { rest = afterURL.dropFirst().drop { $0 == " " } }
        }
        var target = String(rest).trimmingCharacters(in: .whitespaces)
        if let quote = target.first, quote == "'" || quote == "\"" {
            target.removeFirst()
            if let end = target.firstIndex(of: quote) { target = String(target[..<end]) }
        }
        return target.isEmpty ? nil : target
    }

    static func withoutRedirect(_ response: RuleResponse) -> RuleResponse {
        var stripped = response
        stripped.headers.removeAll { redirectHeaderNames.contains($0.name.lowercased()) }
        return stripped
    }

    /// `after` with the URL and `Host` header of `before`; everything else as `after` has it.
    static func keepingTarget(of before: RuleRequest, in after: RuleRequest) -> RuleRequest {
        var kept = after
        if authority(before.url) != authority(after.url) { kept.url = before.url }
        let originalHosts = before.headers.filter { $0.name.caseInsensitiveCompare("Host") == .orderedSame }
        let position = after.headers.firstIndex { $0.name.caseInsensitiveCompare("Host") == .orderedSame } ?? 0
        kept.headers.removeAll { $0.name.caseInsensitiveCompare("Host") == .orderedSame }
        kept.headers.insert(contentsOf: originalHosts, at: min(position, kept.headers.count))
        return kept
    }

    static func blockResponse(_ rule: Rule, status: Int) -> RuleResponse {
        let status = HTTPHeaderCheck.allowedStatus.contains(status) ? status : 403
        return RuleResponse(
            status: status,
            headers: [
                RuleHeader(name: "Content-Type", value: "text/plain; charset=utf-8"),
                RuleHeader(name: "X-Sniffer-Blocked", value: "1"),
            ],
            body: Data("Blocked by Sniffer rule \"\(rule.name)\".\n".utf8)
        )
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
                  fitsScript(request.body, active.rule), fitsScript(response.body, active.rule),
                  let host = host(for: active, in: snapshot) else { continue }
            let load = await host.loadHooks()
            guard let loaded = load.hooks else {
                scriptError(active.rule, load.error ?? "Script failed to load")
                if load.timedOut { recordTimeout(active) }
                continue
            }
            guard loaded.onResponse else { continue }
            let run = await host.runResponse(request, response)
            if let error = run.error { scriptError(active.rule, error) }
            if run.timedOut { recordTimeout(active) }
            await sleep(ms: run.delayMs)
            if var rewritten = run.value, rewritten != response || run.delayMs > 0 {
                if active.rule.createdBy == .agent, Self.redirectsElsewhere(rewritten, from: request),
                   !Self.redirectsElsewhere(response, from: request) || Self.redirectHeaders(rewritten) != Self.redirectHeaders(response) {
                    emit(active.rule, .warning, "Agent-made scripts can't redirect to another server; Location and Refresh were removed")
                    rewritten = Self.withoutRedirect(rewritten)
                }
                applied.append(active.rule.name)
                response = rewritten
            }
        }
        return (response, applied)
    }

    private func fitsScript(_ body: Data, _ rule: Rule) -> Bool {
        if body.count <= maxScriptBody { return true }
        emit(rule, .warning, "Skipped: the body is \(body.count) bytes, over the \(maxScriptBody) byte limit for scripts")
        return false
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
        guard scriptsAllowed else {
            result.error = Self.scriptsUnavailableMessage
            return result
        }
        let load = await host.loadHooks()
        guard let loaded = load.hooks else {
            result.error = load.error ?? "Script failed to load"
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

    /// Clears `ctx.state` of a script rule (the app's reset button). A call already running
    /// cannot write its old state back; the context picks up the empty state before its next call.
    public func resetState(ruleID: String) {
        let state = slots.withLock { slots -> ScriptState in
            if let slot = slots[ruleID] { return slot.state }
            let state = ScriptState()
            slots[ruleID] = ScriptSlot(host: nil, state: state)
            return state
        }
        state.reset()
    }

    // MARK: Internals

    static let scriptsUnavailableMessage = "Scripts are disabled: JavaScriptCore's execution time limit is not available on this system, so a runaway script could not be stopped"

    private func matches(_ active: ActiveRule, _ request: RuleRequest) -> Bool {
        switch active.matcher.evaluate(request) {
        case .match: return true
        case .noMatch: return false
        case .timedOut:
            let key = "regex|\(active.rule.id)|\(active.rule.pattern)"
            if reportOnce(key) {
                emit(active.rule, .error, "Pattern took longer than 50 ms to match and was skipped for this request. Simplify the pattern (fewer wildcards, no nested repetition)")
            }
            return false
        }
    }

    /// `true` the first time `key` is seen.
    private func reportOnce(_ key: String) -> Bool {
        reportedOnce.withLock { $0.insert(key).inserted }
    }

    private func host(for active: ActiveRule, in snapshot: RuleSnapshot) -> ScriptHost? {
        let rule = active.rule
        guard scriptsAllowed else {
            if reportOnce("unavailable|\(rule.id)") { emit(rule, .error, Self.scriptsUnavailableMessage) }
            return nil
        }
        guard let source = active.scriptSource else {
            emit(rule, .error, "Script file missing: \(rule.script?.file ?? "?")")
            return nil
        }
        guard !isTripped(rule.id, source: source) else { return nil }
        return slots.withLock { slots -> ScriptHost in
            let state = slots[rule.id]?.state ?? ScriptState()
            if let existing = slots[rule.id]?.host, existing.source == source, existing.ruleName == rule.name, !existing.isPoisoned {
                return existing
            }
            // New rule, edited source or a stuck context: start a new context; ctx.state is per rule ID.
            let host = ScriptHost(
                ruleID: rule.id,
                ruleName: rule.name,
                source: source,
                fileName: active.contentURL?.path ?? (rule.script?.file ?? "script.js"),
                state: state,
                timeLimit: scriptTimeLimit,
                log: { [weak self] entry in self?.publish(entry) }
            )
            slots[rule.id] = ScriptSlot(host: host, state: state)
            // Forget rules that no longer exist at all (disabled rules keep their state).
            let known = snapshot.ruleFiles
            for key in slots.keys where known[key] == nil && key != rule.id {
                slots.removeValue(forKey: key)
            }
            breakers.withLock { breakers in
                for key in breakers.keys where known[key] == nil { breakers.removeValue(forKey: key) }
            }
            return host
        }
    }

    /// A rule switched off by the circuit breaker stays off until its source changes.
    private func isTripped(_ ruleID: String, source: String) -> Bool {
        breakers.withLock { breakers in
            guard let tripped = breakers[ruleID]?.trippedSource else { return false }
            if tripped == source { return true }
            breakers[ruleID] = nil
            return false
        }
    }

    private func recordTimeout(_ active: ActiveRule) {
        guard let source = active.scriptSource else { return }
        let now = ContinuousClock.now
        let tripped = breakers.withLock { breakers -> Bool in
            var breaker = breakers[active.rule.id] ?? Breaker()
            guard breaker.trippedSource == nil else { return false }
            breaker.timeouts = breaker.timeouts.filter { now - $0 < Self.breakerWindow } + [now]
            var tripped = false
            if breaker.timeouts.count >= Self.breakerThreshold {
                breaker.timeouts = []
                breaker.trippedSource = source
                tripped = true
            }
            breakers[active.rule.id] = breaker
            return tripped
        }
        if tripped {
            emit(active.rule, .error, "Script timed out \(Self.breakerThreshold) times within a minute and is switched off until its file changes")
        }
    }

    private func mapLocalResponse(_ active: ActiveRule) -> RuleResponse {
        let config = active.rule.mapLocal ?? MapLocalConfig()
        var body = Data()
        if let file = config.bodyFile {
            if let url = active.contentURL {
                switch bodyReader.read(url, inside: active.folderDir) {
                case .success(let data):
                    body = data
                case .failure(let failure):
                    emit(active.rule, .error, "\(failure.message(file: file)); answering with an empty body")
                }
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

    /// Script errors of a cancelled request (client gone) are not worth a log line.
    private func scriptError(_ rule: Rule, _ message: String) {
        guard !Task.isCancelled else { return }
        emit(rule, .error, message)
    }

    private func emit(_ rule: Rule, _ level: RuleLogLevel, _ message: String) {
        publish(RuleLogEntry(ruleID: rule.id, ruleName: rule.name, level: level, message: message))
    }

    private func publish(_ entry: RuleLogEntry) {
        onLog?(entry)
        logBroadcaster.yield(entry)
    }
}
