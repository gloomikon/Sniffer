import Foundation

// MARK: - Exchange types

/// One HTTP header line. Order and duplicates are preserved.
public struct RuleHeader: Codable, Sendable, Hashable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// The request as the rule engine sees it.
public struct RuleRequest: Sendable, Hashable {
    public var method: String
    /// Full URL, e.g. `https://api.x.com/v1/me?a=1`.
    public var url: String
    public var headers: [RuleHeader]
    public var body: Data

    public init(method: String, url: String, headers: [RuleHeader] = [], body: Data = Data()) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// A response produced by a rule or passed through `onResponse` hooks.
public struct RuleResponse: Sendable, Hashable {
    public var status: Int
    public var headers: [RuleHeader]
    public var body: Data

    public init(status: Int, headers: [RuleHeader] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

// MARK: - Rule model

public enum RuleKind: String, Codable, Sendable, Hashable {
    case mapLocal
    case script
}

public enum PatternKind: String, Codable, Sendable, Hashable {
    case wildcard
    case regex
}

public enum RuleCreator: String, Codable, Sendable, Hashable {
    case user
    case agent
}

/// Map Local: answer from a file next to the rule, the request never reaches the server.
public struct MapLocalConfig: Codable, Sendable, Hashable {
    public var status: Int
    /// Ordered header list. On disk it may also be written by hand as a `{"Name": "value"}` object.
    public var headers: [RuleHeader]
    /// Body file name relative to the folder directory. `nil` = empty body.
    public var bodyFile: String?
    public var delayMs: Int?

    public init(status: Int = 200, headers: [RuleHeader] = [], bodyFile: String? = nil, delayMs: Int? = nil) {
        self.status = status
        self.headers = headers
        self.bodyFile = bodyFile
        self.delayMs = delayMs
    }

    private enum CodingKeys: String, CodingKey {
        case status, headers, bodyFile, delayMs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(Int.self, forKey: .status) ?? 200
        if let list = try? c.decodeIfPresent([RuleHeader].self, forKey: .headers) {
            headers = list
        } else if let map = try c.decodeIfPresent([String: String].self, forKey: .headers) {
            headers = map.sorted { $0.key < $1.key }.map { RuleHeader(name: $0.key, value: $0.value) }
        } else {
            headers = []
        }
        bodyFile = try c.decodeIfPresent(String.self, forKey: .bodyFile)
        delayMs = try c.decodeIfPresent(Int.self, forKey: .delayMs)
    }
}

/// Script: a JavaScript file next to the rule, with `onRequest` / `onResponse` hooks.
public struct ScriptConfig: Codable, Sendable, Hashable {
    /// `.js` file name relative to the folder directory.
    public var file: String

    public init(file: String) {
        self.file = file
    }
}

public struct Rule: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var order: Int
    public var kind: RuleKind
    /// Optional HTTP method filter, case-insensitive. `nil`, empty or `*` = any method.
    public var method: String?
    public var pattern: String
    public var patternKind: PatternKind
    public var createdBy: RuleCreator
    public var createdAt: Date
    public var mapLocal: MapLocalConfig?
    public var script: ScriptConfig?

    public init(
        id: String = UUID().uuidString,
        name: String,
        enabled: Bool = true,
        order: Int = 0,
        kind: RuleKind,
        method: String? = nil,
        pattern: String,
        patternKind: PatternKind = .wildcard,
        createdBy: RuleCreator = .user,
        createdAt: Date = Date(),
        mapLocal: MapLocalConfig? = nil,
        script: ScriptConfig? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.order = order
        self.kind = kind
        self.method = method
        self.pattern = pattern
        self.patternKind = patternKind
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.mapLocal = mapLocal
        self.script = script
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, order, kind, method, pattern, patternKind, createdBy, createdAt, mapLocal, script
    }

    /// Lenient decoding so hand-written files only need `id`, `kind` and `pattern`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(RuleKind.self, forKey: .kind)
        pattern = try c.decode(String.self, forKey: .pattern)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? pattern
        // A hand-written rule without "enabled" stays off until turned on in Sniffer.
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        method = try c.decodeIfPresent(String.self, forKey: .method)
        patternKind = try c.decodeIfPresent(PatternKind.self, forKey: .patternKind) ?? .wildcard
        createdBy = try c.decodeIfPresent(RuleCreator.self, forKey: .createdBy) ?? .user
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        mapLocal = try c.decodeIfPresent(MapLocalConfig.self, forKey: .mapLocal)
        script = try c.decodeIfPresent(ScriptConfig.self, forKey: .script)
    }

    /// The file holding this rule's content (map-local body or script source), relative to its folder.
    public var contentFile: String? {
        switch kind {
        case .mapLocal: mapLocal?.bodyFile
        case .script: script?.file
        }
    }
}

public struct RuleFolder: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var order: Int
    /// Sorted by `order`. Not stored in `folder.json`: each rule has its own file.
    public var rules: [Rule]

    public init(id: String = UUID().uuidString, name: String, enabled: Bool = true, order: Int = 0, rules: [Rule] = []) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.order = order
        self.rules = rules
    }
}

// MARK: - Logs

public enum RuleLogLevel: String, Codable, Sendable, Hashable {
    case info
    case warning
    case error
}

public struct RuleLogEntry: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var date: Date
    public var ruleID: String
    public var ruleName: String
    public var level: RuleLogLevel
    public var message: String

    public init(id: UUID = UUID(), date: Date = Date(), ruleID: String, ruleName: String, level: RuleLogLevel, message: String) {
        self.id = id
        self.date = date
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.level = level
        self.message = message
    }
}

// MARK: - Engine results

public enum RequestOutcome: Sendable, Hashable {
    /// Send the (possibly rewritten) request upstream. Pass `responseHooks` to `handleResponse`.
    case forward(RuleRequest, responseHooks: [String], applied: [String])
    /// Answer the client without contacting the server.
    case respond(RuleResponse, applied: [String])

    public var applied: [String] {
        switch self {
        case .forward(_, _, let applied), .respond(_, let applied): applied
        }
    }
}

/// What a script's `onRequest` decided.
public enum ScriptRequestOutcome: Sendable, Hashable {
    case forward(RuleRequest)
    case respond(RuleResponse)
}

public struct ScriptTestResult: Sendable, Hashable {
    public var definesOnRequest: Bool
    public var definesOnResponse: Bool
    /// `nil` when the script has no `onRequest` or it failed.
    public var requestOutcome: ScriptRequestOutcome?
    /// Result of `onResponse`, when a response was given and the request was forwarded.
    public var response: RuleResponse?
    public var logs: [RuleLogEntry]
    /// First load or runtime error, if any.
    public var error: String?
    /// Total `delay(ms)` requested by the script (not slept during a test).
    public var delayMs: Int
}

public struct RuleLoadError: Sendable, Hashable {
    /// Path relative to the rules root.
    public var path: String
    public var message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }
}

// MARK: - Header and status checks

/// Limits for headers and statuses produced by rules (Map Local files and scripts).
enum HTTPHeaderCheck {
    /// Statuses a rule may answer with.
    static let allowedStatus = 200...599

    /// RFC 9110 `token`: visible ASCII except separators.
    static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                return true
            default:
                return "!#$%&'*+-.^_`|~".utf8.contains(byte)
            }
        }
    }

    /// No CR, LF or NUL (no header splitting or smuggling).
    static func isValidValue(_ value: String) -> Bool {
        !value.utf8.contains { $0 == 0x0D || $0 == 0x0A || $0 == 0x00 }
    }
}
