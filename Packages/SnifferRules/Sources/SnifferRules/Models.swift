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

public enum RuleKind: String, Codable, Sendable, Hashable, CaseIterable {
    case mapLocal
    case mapRemote
    case block
    case script

    /// Short name for lists and menus.
    public var title: String {
        switch self {
        case .mapLocal: "Map Local"
        case .mapRemote: "Map Remote"
        case .block: "Block"
        case .script: "Script"
        }
    }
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

/// Map Remote: send matching requests to another server. Components given in `destination`
/// replace the request's; the rest are kept.
///
/// - scheme: from `destination` when given (`http://localhost:3000`), else the request's.
/// - host: always from `destination`.
/// - port: `destination`'s explicit port; else the default port of the resulting scheme when
///   the scheme or host changed; else the request's port.
/// - path: `preservePath` on (default): `destination`'s path is a prefix and the request's path
///   follows it (`http://localhost:3000/api` + `/v1/me` = `/api/v1/me`). Off: `destination`'s path
///   replaces it (`/` when empty).
/// - query: `preserveQuery` on (default): `destination`'s query items, then the request's. Off:
///   only `destination`'s query.
/// The `Host` header follows the new host and port.
public struct MapRemoteConfig: Codable, Sendable, Hashable {
    public var destination: String
    public var preservePath: Bool
    public var preserveQuery: Bool

    public init(destination: String, preservePath: Bool = true, preserveQuery: Bool = true) {
        self.destination = destination
        self.preservePath = preservePath
        self.preserveQuery = preserveQuery
    }

    private enum CodingKeys: String, CodingKey {
        case destination, preservePath, preserveQuery
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? ""
        preservePath = try c.decodeIfPresent(Bool.self, forKey: .preservePath) ?? true
        preserveQuery = try c.decodeIfPresent(Bool.self, forKey: .preserveQuery) ?? true
    }
}

public enum BlockAction: String, Codable, Sendable, Hashable, CaseIterable {
    /// Answer locally with `status` (403 by default) and a short text body.
    case respond
    /// Close the client connection without an answer.
    case drop
}

/// Block List: matching requests never reach the server.
public struct BlockConfig: Codable, Sendable, Hashable {
    public var action: BlockAction
    /// Status for `.respond`.
    public var status: Int

    public init(action: BlockAction = .respond, status: Int = 403) {
        self.action = action
        self.status = status
    }

    private enum CodingKeys: String, CodingKey {
        case action, status
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        action = try c.decodeIfPresent(BlockAction.self, forKey: .action) ?? .respond
        status = try c.decodeIfPresent(Int.self, forKey: .status) ?? 403
    }
}

/// Set on rules that came from a `.snifferrules` archive until the owner reviews them.
/// A rule with this set never runs, whatever its `enabled` says.
public struct RuleImportInfo: Codable, Sendable, Hashable {
    public var date: Date
    /// Archive file name it came from.
    public var source: String
    /// Whether the rule was on in the archive (preselected in the review).
    public var enabledInArchive: Bool

    public init(date: Date = Date(), source: String, enabledInArchive: Bool) {
        self.date = date
        self.source = source
        self.enabledInArchive = enabledInArchive
    }
}

/// Set on a folder made by importing an archive.
public struct FolderImportInfo: Codable, Sendable, Hashable {
    public var date: Date
    /// Archive file name.
    public var source: String
    /// The folder's ID on the Mac that exported it: a later archive of the same folder can replace this one.
    public var sourceFolderID: String

    public init(date: Date = Date(), source: String, sourceFolderID: String) {
        self.date = date
        self.source = source
        self.sourceFolderID = sourceFolderID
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
    public var mapRemote: MapRemoteConfig?
    public var block: BlockConfig?
    public var script: ScriptConfig?
    /// Came from an archive and not reviewed yet: never runs.
    public var imported: RuleImportInfo?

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
        mapRemote: MapRemoteConfig? = nil,
        block: BlockConfig? = nil,
        script: ScriptConfig? = nil,
        imported: RuleImportInfo? = nil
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
        self.mapRemote = mapRemote
        self.block = block
        self.script = script
        self.imported = imported
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, order, kind, method, pattern, patternKind, createdBy, createdAt, mapLocal, mapRemote, block, script, imported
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
        mapRemote = try c.decodeIfPresent(MapRemoteConfig.self, forKey: .mapRemote)
        block = try c.decodeIfPresent(BlockConfig.self, forKey: .block)
        script = try c.decodeIfPresent(ScriptConfig.self, forKey: .script)
        imported = try c.decodeIfPresent(RuleImportInfo.self, forKey: .imported)
    }

    /// The file holding this rule's content (map-local body or script source), relative to its folder.
    public var contentFile: String? {
        switch kind {
        case .mapLocal: mapLocal?.bodyFile
        case .script: script?.file
        case .mapRemote, .block: nil
        }
    }

    /// Needs the owner's review before it may run.
    public var needsReview: Bool { imported != nil }
}

public struct RuleFolder: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var order: Int
    /// Where the folder came from, when it was imported. Rules carry their own review flag.
    public var imported: FolderImportInfo?
    /// Sorted by `order`. Not stored in `folder.json`: each rule has its own file.
    public var rules: [Rule]

    public init(id: String = UUID().uuidString, name: String, enabled: Bool = true, order: Int = 0,
                imported: FolderImportInfo? = nil, rules: [Rule] = []) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.order = order
        self.imported = imported
        self.rules = rules
    }

    /// Rules still waiting for review after an import.
    public var rulesNeedingReview: [Rule] { rules.filter(\.needsReview) }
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
    /// Close the client connection without an answer (Block List, "drop").
    case drop(applied: [String])

    public var applied: [String] {
        switch self {
        case .forward(_, _, let applied), .respond(_, let applied), .drop(let applied): applied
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
