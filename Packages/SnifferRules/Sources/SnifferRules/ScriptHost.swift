import CommonCrypto
import Foundation
import JavaScriptCore
import Synchronization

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

    enum RequestResult: Sendable {
        case forward(RuleRequest)
        case respond(RuleResponse)
    }

    struct Run<Value: Sendable>: Sendable {
        var value: Value?
        var delayMs: Int
        var error: String?
    }

    let ruleID: String
    let ruleName: String
    let source: String
    let fileName: String
    let timeLimit: Double

    private let queue: DispatchQueue
    private let log: @Sendable (RuleLogEntry) -> Void
    /// Last known `ctx.state` as JSON, kept on the Swift side so it survives context re-creation.
    private let savedState: Mutex<String>
    private let poisonedFlag = Mutex(false)

    // Queue-confined.
    private var context: JSContext?
    private var hooks: Hooks?
    private var loadError: String?
    private var loadFailed = false
    private let exceptionBox = ExceptionBox()

    init(
        ruleID: String,
        ruleName: String,
        source: String,
        fileName: String,
        initialState: String = "{}",
        timeLimit: Double = 1.0,
        log: @escaping @Sendable (RuleLogEntry) -> Void
    ) {
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.source = source
        self.fileName = fileName
        self.timeLimit = timeLimit
        self.log = log
        self.savedState = Mutex(initialState)
        self.queue = DispatchQueue(label: "SnifferRules.script.\(ruleID)", qos: .userInitiated)
    }

    /// The host got stuck (a call outlived the hard watchdog); the engine must replace it.
    var isPoisoned: Bool { poisonedFlag.withLock { $0 } }
    var currentState: String { savedState.withLock { $0 } }

    // MARK: Public calls

    /// Loads the script if needed and reports which hooks it defines. `nil` if loading failed.
    func loadHooks() async -> (hooks: Hooks?, error: String?) {
        let result: (Hooks?, String?)? = await perform { host in
            host.ensureLoaded()
            return (host.hooks, host.loadError)
        }
        return result ?? (nil, "Script load timed out")
    }

    func resetState() {
        savedState.withLock { $0 = "{}" }
        queue.async { [self] in
            guard let context else { return }
            _ = context.objectForKeyedSubscript("__sniffer")?.objectForKeyedSubscript("reset")?.call(withArguments: [])
        }
    }

    func runRequest(_ request: RuleRequest) async -> Run<RequestResult> {
        let input = Self.encode(request)
        let result: Run<RequestResult>? = await perform { host in
            let (json, error) = host.call("runRequest", input, hook: "onRequest")
            guard let json else { return Run(value: nil, delayMs: 0, error: error) }
            let delay = (json["delay"] as? NSNumber)?.intValue ?? 0
            if let response = json["response"] as? [String: Any] {
                return Run(value: .respond(Self.decodeResponse(response, original: nil)), delayMs: delay, error: nil)
            }
            if let out = json["request"] as? [String: Any] {
                return Run(value: .forward(Self.decodeRequest(out, original: request)), delayMs: delay, error: nil)
            }
            return Run(value: nil, delayMs: delay, error: "onRequest: unexpected result")
        }
        return result ?? Run(value: nil, delayMs: 0, error: "onRequest timed out")
    }

    func runResponse(_ request: RuleRequest, _ response: RuleResponse) async -> Run<RuleResponse> {
        let reqInput = Self.encode(request)
        let resInput = Self.encode(response)
        let result: Run<RuleResponse>? = await perform { host in
            let (json, error) = host.call("runResponse", reqInput, resInput, hook: "onResponse")
            guard let json else { return Run(value: nil, delayMs: 0, error: error) }
            let delay = (json["delay"] as? NSNumber)?.intValue ?? 0
            guard let out = json["response"] as? [String: Any] else {
                return Run(value: nil, delayMs: delay, error: "onResponse: unexpected result")
            }
            return Run(value: Self.decodeResponse(out, original: response), delayMs: delay, error: nil)
        }
        return result ?? Run(value: nil, delayMs: 0, error: "onResponse timed out")
    }

    // MARK: Queue plumbing

    /// Runs `work` on the host queue. Returns `nil` if it did not finish within the hard
    /// watchdog (counted from enqueueing, so it also covers waiting behind other calls of the
    /// same rule); the host is then marked poisoned and the engine replaces it. Normally the
    /// JavaScriptCore time limit ends a runaway call long before this fires.
    private func perform<T: Sendable>(_ work: @escaping @Sendable (ScriptHost) -> T) async -> T? {
        let once = Mutex(false)
        let hardLimit = max(timeLimit * 3, timeLimit + 2)
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let resume: @Sendable (T?) -> Bool = { value in
                let first = once.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if first { continuation.resume(returning: value) }
                return first
            }
            queue.async { [self] in
                _ = resume(work(self))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + hardLimit) { [self] in
                if resume(nil) {
                    poisonedFlag.withLock { $0 = true }
                }
            }
        }
    }

    // MARK: Queue-confined

    private func ensureLoaded() {
        guard context == nil, !loadFailed else { return }
        loadFailed = true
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
        let setup = ctx.objectForKeyedSubscript("__sniffer")?.objectForKeyedSubscript("setup")
        let ruleJSON = Self.jsonString(["id": ruleID, "name": ruleName])
        _ = setup?.call(withArguments: [ruleJSON, savedState.withLock { $0 }])

        let started = DispatchTime.now()
        ctx.evaluateScript(source, withSourceURL: URL(fileURLWithPath: fileName))
        if let message = box.take() {
            loadError = timedOut(since: started) ? "Script timed out while loading" : "Load error: \(message)"
            return
        }
        let hooksJSON = ctx.objectForKeyedSubscript("__sniffer")?.objectForKeyedSubscript("hooks")?.call(withArguments: [])?.toString() ?? "{}"
        let parsed = Self.parseJSON(hooksJSON) ?? [:]
        hooks = Hooks(onRequest: parsed["onRequest"] as? Bool ?? false, onResponse: parsed["onResponse"] as? Bool ?? false)
        context = ctx
        loadFailed = false
    }

    /// Calls a `__sniffer` entry point. Returns the parsed result or an error message.
    private func call(_ entry: String, _ args: String..., hook: String) -> ([String: Any]?, String?) {
        ensureLoaded()
        guard let context else { return (nil, loadError ?? "Script not loaded") }
        guard let fn = context.objectForKeyedSubscript("__sniffer")?.objectForKeyedSubscript(entry) else {
            return (nil, "Internal error: missing \(entry)")
        }
        exceptionBox.reset()
        let started = DispatchTime.now()
        let value = fn.call(withArguments: args)
        if let message = exceptionBox.take() {
            if timedOut(since: started) {
                // A terminated VM is not reused: start clean next time (state is kept on the Swift side).
                self.context = nil
                self.loadFailed = false
                return (nil, "\(hook) timed out after \(Int(timeLimit * 1000)) ms")
            }
            return (nil, "\(hook): \(message)")
        }
        guard let string = value?.toString(), let json = Self.parseJSON(string) else {
            return (nil, "\(hook): unexpected result")
        }
        if let state = json["state"] as? String {
            savedState.withLock { $0 = state }
        }
        return (json, nil)
    }

    private func timedOut(since start: DispatchTime) -> Bool {
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        return elapsed >= timeLimit * 0.9
    }

    private func installBridge(in ctx: JSContext) {
        let ruleID = self.ruleID
        let ruleName = self.ruleName
        let log = self.log
        let bridge = JSValue(newObjectIn: ctx)

        let logFn: @convention(block) (String, String) -> Void = { level, message in
            log(RuleLogEntry(ruleID: ruleID, ruleName: ruleName, level: RuleLogLevel(rawValue: level) ?? .info, message: message))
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

    private static func decodeHeaders(_ value: Any?) -> [RuleHeader] {
        guard let list = value as? [[Any]] else { return [] }
        return list.compactMap { pair in
            guard pair.count == 2, let name = pair[0] as? String, let value = pair[1] as? String else { return nil }
            return RuleHeader(name: name, value: value)
        }
    }

    private static func decodeBody(_ json: [String: Any], original: Data?) -> Data {
        let changed = json["bodyChanged"] as? Bool ?? true
        if !changed, let original { return original }
        if let s = json["body"] as? String { return Data(s.utf8) }
        // `null` after a change = cleared body; `null` unchanged = binary body kept above.
        return Data()
    }

    private static func decodeRequest(_ json: [String: Any], original: RuleRequest) -> RuleRequest {
        RuleRequest(
            method: json["method"] as? String ?? original.method,
            url: json["url"] as? String ?? original.url,
            headers: decodeHeaders(json["headers"]),
            body: decodeBody(json, original: original.body)
        )
    }

    private static func decodeResponse(_ json: [String: Any], original: RuleResponse?) -> RuleResponse {
        RuleResponse(
            status: (json["status"] as? NSNumber)?.intValue ?? original?.status ?? 200,
            headers: decodeHeaders(json["headers"]),
            body: decodeBody(json, original: original?.body)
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
