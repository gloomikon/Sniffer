import CommonCrypto
import Foundation
import JavaScriptCore
import Synchronization

/// `ctx.state` of one script rule, kept by the engine per rule ID and shared by every host
/// (JavaScript context) it creates for that rule, so replacing a context never loses or forks state.
///
/// Only the current owner (the newest host) may write. `reset()` bumps the generation: a call that
/// started before the reset cannot write its old state back, and the owner reloads the fresh state
/// before its next call.
final class ScriptState: Sendable {
    private struct Value {
        var json = "{}"
        var generation = 0
        var owner: UUID?
    }

    private let value = Mutex(Value())

    init() {}

    func claim(by owner: UUID) {
        value.withLock { $0.owner = owner }
    }

    func read() -> (json: String, generation: Int) {
        value.withLock { ($0.json, $0.generation) }
    }

    var json: String { value.withLock { $0.json } }

    /// Saves `json` if `owner` still owns the state and nothing reset it since `generation` was read.
    @discardableResult
    func write(_ json: String, owner: UUID, generation: Int) -> Bool {
        value.withLock { v in
            guard v.owner == owner, v.generation == generation else { return false }
            v.json = json
            return true
        }
    }

    func reset() {
        value.withLock { v in
            v.json = "{}"
            v.generation += 1
        }
    }
}

/// One script rule's JavaScript context.
///
/// A `JSContext` is not thread-safe, so everything touching it runs on the host's private serial
/// queue, never on the caller's thread. Each host has its own `JSVirtualMachine`, so the execution
/// time limit applies to this rule only.
final class ScriptHost: @unchecked Sendable {
    struct Hooks: Sendable {
        var onRequest: Bool
        var onResponse: Bool
    }

    struct Load: Sendable {
        var hooks: Hooks?
        var error: String?
        /// Loading ran out of time (JavaScriptCore limit or the hard watchdog).
        var timedOut = false
    }

    enum RequestResult: Sendable {
        case forward(RuleRequest)
        case respond(RuleResponse)
    }

    struct Run<Value: Sendable>: Sendable {
        var value: Value?
        var delayMs: Int
        var error: String?
        /// The call ran out of time (JavaScriptCore limit or the hard watchdog).
        var timedOut = false
    }

    /// Calls waiting or running on one host; more are refused (the rule is skipped for them).
    static let maxPendingCalls = 8
    /// Longest `console.*` message kept, in UTF-8 bytes.
    static let maxLogMessageBytes = 8 * 1024
    /// `console.*` messages kept per call; the rest are dropped.
    static let maxLogsPerCall = 50
    /// Largest serialized `ctx.state`, in UTF-8 bytes.
    static let maxStateBytes = 1024 * 1024

    let ruleID: String
    let ruleName: String
    let source: String
    let fileName: String
    let timeLimit: Double
    let token = UUID()

    private let queue: DispatchQueue
    private let log: @Sendable (RuleLogEntry) -> Void
    private let state: ScriptState
    private let poisonedFlag = Mutex(false)
    private let pending = Mutex(0)
    /// Calls queued but not started: cancelled when the host is poisoned.
    private let waiting = Mutex<[UUID: @Sendable () -> Void]>([:])

    // Queue-confined.
    private var context: JSContext?
    private var hooks: Hooks?
    private var loadError: String?
    private var loadFailed = false
    private var loadTimedOut = false
    private var loadedGeneration = -1
    private let exceptionBox = ExceptionBox()
    private let logBudget = LogBudget()

    init(
        ruleID: String,
        ruleName: String,
        source: String,
        fileName: String,
        state: ScriptState = ScriptState(),
        timeLimit: Double = 1.0,
        log: @escaping @Sendable (RuleLogEntry) -> Void
    ) {
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.source = source
        self.fileName = fileName
        self.timeLimit = timeLimit
        self.log = log
        self.state = state
        self.queue = DispatchQueue(label: "SnifferRules.script.\(ruleID)", qos: .userInitiated)
        state.claim(by: token)
    }

    /// The host got stuck (a call outlived the hard watchdog); the engine must replace it.
    var isPoisoned: Bool { poisonedFlag.withLock { $0 } }

    // MARK: Public calls

    /// Loads the script if needed and reports which hooks it defines. `hooks == nil` if loading failed.
    func loadHooks() async -> Load {
        let result: Outcome<Load> = await perform { host in
            host.ensureLoaded()
            return Load(hooks: host.hooks, error: host.loadError, timedOut: host.loadTimedOut)
        }
        switch result {
        case .done(let load): return load
        case .timedOut: return Load(hooks: nil, error: "Script load timed out", timedOut: true)
        case .overloaded: return Load(hooks: nil, error: Self.overloadedMessage)
        case .abandoned: return Load(hooks: nil, error: "Script call cancelled")
        }
    }

    func runRequest(_ request: RuleRequest) async -> Run<RequestResult> {
        let input = Self.encode(request)
        let result: Outcome<Run<RequestResult>> = await perform { host in
            let (json, error, timedOut) = host.call("runRequest", input, hook: "onRequest")
            guard let json else { return Run(value: nil, delayMs: 0, error: error, timedOut: timedOut) }
            let delay = (json["delay"] as? NSNumber)?.intValue ?? 0
            if let response = json["response"] as? [String: Any] {
                guard let decoded = host.decodeResponse(response, original: nil, hook: "onRequest") else {
                    return Run(value: nil, delayMs: delay, error: "onRequest: invalid response status")
                }
                return Run(value: .respond(decoded), delayMs: delay, error: nil)
            }
            if let out = json["request"] as? [String: Any] {
                return Run(value: .forward(host.decodeRequest(out, original: request)), delayMs: delay, error: nil)
            }
            return Run(value: nil, delayMs: delay, error: "onRequest: unexpected result")
        }
        return Self.unwrap(result, hook: "onRequest")
    }

    func runResponse(_ request: RuleRequest, _ response: RuleResponse) async -> Run<RuleResponse> {
        let reqInput = Self.encode(request)
        let resInput = Self.encode(response)
        let result: Outcome<Run<RuleResponse>> = await perform { host in
            let (json, error, timedOut) = host.call("runResponse", reqInput, resInput, hook: "onResponse")
            guard let json else { return Run(value: nil, delayMs: 0, error: error, timedOut: timedOut) }
            let delay = (json["delay"] as? NSNumber)?.intValue ?? 0
            guard let out = json["response"] as? [String: Any] else {
                return Run(value: nil, delayMs: delay, error: "onResponse: unexpected result")
            }
            guard let decoded = host.decodeResponse(out, original: response, hook: "onResponse") else {
                return Run(value: nil, delayMs: delay, error: "onResponse: invalid response status")
            }
            return Run(value: decoded, delayMs: delay, error: nil)
        }
        return Self.unwrap(result, hook: "onResponse")
    }

    private static let overloadedMessage = "Too many calls waiting for this script (\(maxPendingCalls)); rule skipped for this request"

    private static func unwrap<T>(_ outcome: Outcome<Run<T>>, hook: String) -> Run<T> {
        switch outcome {
        case .done(let run): run
        case .timedOut: Run(value: nil, delayMs: 0, error: "\(hook) timed out", timedOut: true)
        case .overloaded: Run(value: nil, delayMs: 0, error: overloadedMessage)
        case .abandoned: Run(value: nil, delayMs: 0, error: "\(hook) cancelled")
        }
    }

    // MARK: Queue plumbing

    enum Outcome<T: Sendable>: Sendable {
        case done(T)
        /// The hard watchdog fired; the host is poisoned.
        case timedOut
        /// Too many calls already pending on this host.
        case overloaded
        /// The caller's task was cancelled or the host was poisoned before the work started.
        case abandoned
    }

    /// Runs `work` on the host queue.
    ///
    /// - At most `maxPendingCalls` calls wait or run per host; extra calls return `.overloaded`.
    /// - Work whose caller is gone (task cancelled, host poisoned) is skipped when it reaches the queue.
    /// - The hard watchdog, max(3 × limit, limit + 2 s), counts from when the work starts on the
    ///   queue. If it fires the host is poisoned (the engine replaces it) and calls still waiting
    ///   behind it are abandoned. Normally the JavaScriptCore time limit ends a runaway call long
    ///   before this.
    private func perform<T: Sendable>(_ work: @escaping @Sendable (ScriptHost) -> T) async -> Outcome<T> {
        if isPoisoned || Task.isCancelled { return .abandoned }
        let admitted = pending.withLock { n -> Bool in
            guard n < Self.maxPendingCalls else { return false }
            n += 1
            return true
        }
        guard admitted else { return .overloaded }
        let call = PendingCall<T>()
        let id = UUID()
        let hardLimit = max(timeLimit * 3, timeLimit + 2)
        waiting.withLock { $0[id] = { call.finish(.abandoned) } }
        queue.async { [self] in
            defer { pending.withLock { $0 -= 1 } }
            waiting.withLock { $0[id] = nil }
            guard !call.isFinished else { return }
            let watchdog = DispatchWorkItem { [self] in
                if call.finish(.timedOut) { poison() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + hardLimit, execute: watchdog)
            let value = work(self)
            watchdog.cancel()
            call.finish(.done(value))
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                call.install(continuation)
            }
        } onCancel: {
            call.finish(.abandoned)
        }
    }

    private func poison() {
        poisonedFlag.withLock { $0 = true }
        let cancels = waiting.withLock { w -> [@Sendable () -> Void] in
            defer { w.removeAll() }
            return Array(w.values)
        }
        for cancel in cancels { cancel() }
    }

    // MARK: Queue-confined

    private func ensureLoaded() {
        guard context == nil, !loadFailed else { return }
        loadFailed = true
        loadTimedOut = false
        hooks = nil
        loadError = nil
        guard let ctx = JSContext() else {
            loadError = "Could not create a JavaScript context"
            return
        }
        let box = exceptionBox
        ctx.exceptionHandler = { _, exception in
            box.capture(exception)
        }
        ctx.name = "Sniffer: \(ruleName)"
        ScriptTimeLimit.apply(to: ctx, seconds: timeLimit)
        installBridge(in: ctx)

        box.reset()
        ctx.evaluateScript(scriptPrelude, withSourceURL: URL(string: "sniffer-prelude.js"))
        if let message = box.take() {
            loadError = "Internal prelude error: \(message)"
            return
        }
        setUpState(in: ctx)

        logBudget.reset()
        let started = DispatchTime.now()
        ctx.evaluateScript(source, withSourceURL: URL(fileURLWithPath: fileName))
        if let message = box.take() {
            loadTimedOut = timedOut(since: started)
            loadError = loadTimedOut ? "Script timed out while loading" : "Load error: \(message)"
            return
        }
        let hooksJSON = ctx.objectForKeyedSubscript("__sniffer")?.objectForKeyedSubscript("hooks")?.call(withArguments: [])?.toString() ?? "{}"
        let parsed = Self.parseJSON(hooksJSON) ?? [:]
        hooks = Hooks(onRequest: parsed["onRequest"] as? Bool ?? false, onResponse: parsed["onResponse"] as? Bool ?? false)
        context = ctx
        loadFailed = false
    }

    /// Loads the shared state into the context (on load, and after a reset).
    private func setUpState(in ctx: JSContext) {
        let (json, generation) = state.read()
        let setup = ctx.objectForKeyedSubscript("__sniffer")?.objectForKeyedSubscript("setup")
        let ruleJSON = Self.jsonString(["id": ruleID, "name": ruleName])
        _ = setup?.call(withArguments: [ruleJSON, json])
        loadedGeneration = generation
    }

    /// Calls a `__sniffer` entry point. Returns the parsed result or an error message.
    private func call(_ entry: String, _ args: String..., hook: String) -> ([String: Any]?, String?, Bool) {
        ensureLoaded()
        guard let context else { return (nil, loadError ?? "Script not loaded", loadTimedOut) }
        guard let fn = context.objectForKeyedSubscript("__sniffer")?.objectForKeyedSubscript(entry) else {
            return (nil, "Internal error: missing \(entry)", false)
        }
        if state.read().generation != loadedGeneration { setUpState(in: context) }
        let generation = loadedGeneration
        exceptionBox.reset()
        logBudget.reset()
        let started = DispatchTime.now()
        let value = fn.call(withArguments: args)
        if let message = exceptionBox.take() {
            if timedOut(since: started) {
                // A terminated VM is not reused: start clean next time (state is kept on the Swift side).
                self.context = nil
                self.loadFailed = false
                return (nil, "\(hook) timed out after \(Int(timeLimit * 1000)) ms", true)
            }
            return (nil, "\(hook): \(message)", false)
        }
        guard let string = value?.toString(), let json = Self.parseJSON(string) else {
            return (nil, "\(hook): unexpected result", false)
        }
        if let saved = json["state"] as? String {
            if saved.utf8.count > Self.maxStateBytes {
                emit(.error, "ctx.state is larger than \(Self.maxStateBytes / 1024 / 1024) MB when serialized; state not saved")
                setUpState(in: context) // back to the last saved state
            } else if !isPoisoned {
                // A call that outlived the watchdog was already reported as failed: its state is dropped.
                state.write(saved, owner: token, generation: generation)
            }
        }
        return (json, nil, false)
    }

    private func timedOut(since start: DispatchTime) -> Bool {
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        return elapsed >= timeLimit * 0.9
    }

    private func emit(_ level: RuleLogLevel, _ message: String) {
        log(RuleLogEntry(ruleID: ruleID, ruleName: ruleName, level: level, message: message))
    }

    private func installBridge(in ctx: JSContext) {
        let ruleID = self.ruleID
        let ruleName = self.ruleName
        let log = self.log
        let budget = logBudget
        let bridge = JSValue(newObjectIn: ctx)

        let logFn: @convention(block) (String, String) -> Void = { level, message in
            switch budget.take() {
            case .allowed:
                log(RuleLogEntry(ruleID: ruleID, ruleName: ruleName, level: RuleLogLevel(rawValue: level) ?? .info, message: ScriptHost.truncatedLog(message)))
            case .exhaustedNow:
                log(RuleLogEntry(ruleID: ruleID, ruleName: ruleName, level: .warning, message: "More than \(ScriptHost.maxLogsPerCall) console messages in one call; the rest are dropped"))
            case .dropped:
                break
            }
        }
        let b64enc: @convention(block) (String, Bool) -> String = { text, urlSafe in
            let encoded = Data(text.utf8).base64EncodedString()
            return urlSafe ? Base64.urlSafe(encoded) : encoded
        }
        let b64dec: @convention(block) (String) -> Any = { text in
            guard let data = Base64.decode(text) else { return NSNull() }
            return String(decoding: data, as: UTF8.self)
        }
        let hmac: @convention(block) (String) -> String = { input in
            Base64.urlSafe(HMAC.sha256(key: ScriptHost.dummyJWTKey, message: Data(input.utf8)).base64EncodedString())
        }
        let uuid: @convention(block) () -> String = {
            UUID().uuidString.lowercased()
        }
        bridge?.setObject(logFn, forKeyedSubscript: "log" as NSString)
        bridge?.setObject(b64enc, forKeyedSubscript: "b64enc" as NSString)
        bridge?.setObject(b64dec, forKeyedSubscript: "b64dec" as NSString)
        bridge?.setObject(hmac, forKeyedSubscript: "hmac" as NSString)
        bridge?.setObject(uuid, forKeyedSubscript: "uuid" as NSString)
        ctx.setObject(bridge, forKeyedSubscript: "__bridge" as NSString)
    }

    static func truncatedLog(_ message: String) -> String {
        guard message.utf8.count > maxLogMessageBytes else { return message }
        var out = ""
        var bytes = 0
        for ch in message {
            bytes += ch.utf8.count
            if bytes > maxLogMessageBytes { break }
            out.append(ch)
        }
        return out + "… (truncated, \(message.utf8.count) bytes)"
    }

    /// Key for `jwt.sign` signatures. Deliberately public and meaningless.
    static let dummyJWTKey = Data("sniffer-dummy-jwt-key".utf8)

    // MARK: JSON in / out

    private static func encode(_ request: RuleRequest) -> String {
        var comps = URLComponents(string: request.url)
        if comps == nil, let encoded = request.url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            comps = URLComponents(string: encoded)
        }
        var query: [String: Any] = [:]
        for item in comps?.percentEncodedQueryItems ?? [] {
            let name = decodeQueryPart(item.name)
            let value = decodeQueryPart(item.value ?? "")
            if let existing = query[name] {
                if var list = existing as? [String] { list.append(value); query[name] = list } else if let s = existing as? String { query[name] = [s, value] }
            } else {
                query[name] = value
            }
        }
        let path = comps?.percentEncodedPath ?? ""
        let raw: [String: Any] = [
            "method": request.method,
            "url": request.url,
            "host": comps?.host ?? "",
            "path": path.isEmpty ? "/" : path,
            "query": query,
            "headers": request.headers.map { [$0.name, $0.value] },
            "body": bodyString(request.body),
        ]
        return jsonString(raw)
    }

    private static func encode(_ response: RuleResponse) -> String {
        jsonString([
            "status": response.status,
            "headers": response.headers.map { [$0.name, $0.value] },
            "body": bodyString(response.body),
        ])
    }

    private static func decodeQueryPart(_ s: String) -> String {
        let spaced = s.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    /// UTF-8 text as a string; binary (invalid UTF-8) as `null`.
    private static func bodyString(_ data: Data) -> Any {
        String(data: data, encoding: .utf8) ?? NSNull()
    }

    /// Header lines from a script. Names that are not HTTP tokens and values with CR, LF or NUL
    /// are dropped (with a warning), so a script cannot split or smuggle header lines.
    private func decodeHeaders(_ value: Any?, hook: String) -> [RuleHeader] {
        guard let list = value as? [[Any]] else { return [] }
        var dropped: [String] = []
        let headers: [RuleHeader] = list.compactMap { pair in
            guard pair.count == 2, let name = pair[0] as? String, let value = pair[1] as? String else { return nil }
            guard HTTPHeaderCheck.isValidName(name), HTTPHeaderCheck.isValidValue(value) else {
                dropped.append(name)
                return nil
            }
            return RuleHeader(name: name, value: value)
        }
        if !dropped.isEmpty {
            let names = dropped.prefix(5).map { String($0.prefix(40)).debugDescription }.joined(separator: ", ")
            emit(.warning, "\(hook): dropped \(dropped.count) invalid header(s) (\(names)): names must be HTTP tokens, values must not contain CR, LF or NUL")
        }
        return headers
    }

    private static func decodeBody(_ json: [String: Any], original: Data?) -> Data {
        let changed = json["bodyChanged"] as? Bool ?? true
        if !changed, let original { return original }
        if let s = json["body"] as? String { return Data(s.utf8) }
        // `null` after a change = cleared body; `null` unchanged = binary body kept above.
        return Data()
    }

    private func decodeRequest(_ json: [String: Any], original: RuleRequest) -> RuleRequest {
        RuleRequest(
            method: json["method"] as? String ?? original.method,
            url: json["url"] as? String ?? original.url,
            headers: decodeHeaders(json["headers"], hook: "onRequest"),
            body: Self.decodeBody(json, original: original.body)
        )
    }

    /// `nil` when the status is outside 200...599.
    private func decodeResponse(_ json: [String: Any], original: RuleResponse?, hook: String) -> RuleResponse? {
        let status = (json["status"] as? NSNumber)?.intValue ?? original?.status ?? 200
        guard HTTPHeaderCheck.allowedStatus.contains(status) else { return nil }
        return RuleResponse(
            status: status,
            headers: decodeHeaders(json["headers"], hook: hook),
            body: Self.decodeBody(json, original: original?.body)
        )
    }

    static func jsonString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func parseJSON(_ string: String) -> [String: Any]? {
        guard let data = string.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// One `perform` call: resumed exactly once, by the work, the watchdog, cancellation or poisoning.
private final class PendingCall<T: Sendable>: Sendable {
    private struct State {
        var result: ScriptHost.Outcome<T>?
        var continuation: CheckedContinuation<ScriptHost.Outcome<T>, Never>?
    }

    private let state = Mutex(State())

    var isFinished: Bool { state.withLock { $0.result != nil } }

    func install(_ continuation: CheckedContinuation<ScriptHost.Outcome<T>, Never>) {
        let ready = state.withLock { s -> ScriptHost.Outcome<T>? in
            if let result = s.result { return result }
            s.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(returning: ready) }
    }

    /// `true` if this call set the result (the first one wins).
    @discardableResult
    func finish(_ result: ScriptHost.Outcome<T>) -> Bool {
        let (first, continuation) = state.withLock { s -> (Bool, CheckedContinuation<ScriptHost.Outcome<T>, Never>?) in
            guard s.result == nil else { return (false, nil) }
            s.result = result
            defer { s.continuation = nil }
            return (true, s.continuation)
        }
        continuation?.resume(returning: result)
        return first
    }
}

/// Counts `console.*` messages of one call. Queue-confined (the bridge runs on the host queue).
private final class LogBudget: @unchecked Sendable {
    enum Decision { case allowed, exhaustedNow, dropped }
    private var count = 0

    func reset() { count = 0 }

    func take() -> Decision {
        count += 1
        if count <= ScriptHost.maxLogsPerCall { return .allowed }
        return count == ScriptHost.maxLogsPerCall + 1 ? .exhaustedNow : .dropped
    }
}

/// Captures the last JavaScript exception without retaining the context.
private final class ExceptionBox: @unchecked Sendable {
    private var message: String?

    func reset() { message = nil }

    func capture(_ exception: JSValue?) {
        guard let exception else { return }
        var text = exception.toString() ?? "Unknown error"
        if let line = exception.objectForKeyedSubscript("line"), line.isNumber {
            text += " (line \(line.toInt32()))"
        }
        message = text
    }

    func take() -> String? {
        defer { message = nil }
        return message
    }
}

// MARK: - Execution time limit

/// `JSContextGroupSetExecutionTimeLimit` is exported by JavaScriptCore but not in the public
/// headers; it is looked up at runtime. Without it only the Swift-side hard watchdog remains:
/// the call is abandoned after max(3 × limit, limit + 2 s), but the runaway script keeps one thread busy.
enum ScriptTimeLimit {
    private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void

    private static let setLimit: SetLimit? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        var symbol = dlsym(defaultHandle, "JSContextGroupSetExecutionTimeLimit")
        if symbol == nil, let handle = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_LAZY) {
            symbol = dlsym(handle, "JSContextGroupSetExecutionTimeLimit")
        }
        guard let symbol else { return nil }
        return unsafeBitCast(symbol, to: SetLimit.self)
    }()

    static var isAvailable: Bool { setLimit != nil }

    static func apply(to context: JSContext, seconds: Double) {
        guard let setLimit, let global = context.jsGlobalContextRef else { return }
        // A nil callback terminates unconditionally once the limit is hit.
        setLimit(JSContextGetGroup(global), seconds, nil, nil)
    }
}

// MARK: - Small crypto / encoding helpers

enum Base64 {
    static func urlSafe(_ standard: String) -> String {
        var s = standard.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }

    /// Accepts standard and URL-safe alphabets, with or without padding.
    static func decode(_ text: String) -> Data? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

enum HMAC {
    static func sha256(key: Data, message: Data) -> Data {
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.withUnsafeBytes { k in
            message.withUnsafeBytes { m in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), k.baseAddress, key.count, m.baseAddress, message.count, &out)
            }
        }
        return Data(out)
    }
}
