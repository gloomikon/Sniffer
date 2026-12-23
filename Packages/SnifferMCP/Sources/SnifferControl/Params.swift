import Foundation

// Params of each control method (snake_case keys, the same as the MCP tool arguments).
// Decoding applies defaults and limits, so the app receives normalized values.

public struct ListRequestsParams: Codable, Sendable, Hashable {
    public static let defaultLimit = 50
    public static let maxLimit = 500

    /// Substring of the host, case-insensitive.
    public var host: String?
    /// Substring of the client app name, case-insensitive.
    public var app: String?
    /// Exact code ("404") or class ("4xx").
    public var status: String?
    public var method: String?
    /// Substring of the URL, case-insensitive.
    public var search: String?
    /// 1...500, newest first.
    public var limit: Int

    public init(host: String? = nil, app: String? = nil, status: String? = nil, method: String? = nil, search: String? = nil, limit: Int = defaultLimit) {
        self.host = host
        self.app = app
        self.status = status
        self.method = method
        self.search = search
        self.limit = min(max(limit, 1), Self.maxLimit)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status: String? = if let code = try? container.decodeIfPresent(Int.self, forKey: .status) {
            String(code)
        } else {
            try container.decodeIfPresent(String.self, forKey: .status)
        }
        if let status, !Self.isValidStatusFilter(status) {
            throw DecodingError.dataCorruptedError(forKey: .status, in: container, debugDescription: "status must be a code like \"404\" or a class like \"4xx\"")
        }
        self.init(
            host: try container.decodeIfPresent(String.self, forKey: .host),
            app: try container.decodeIfPresent(String.self, forKey: .app),
            status: status,
            method: try container.decodeIfPresent(String.self, forKey: .method)?.uppercased(),
            search: try container.decodeIfPresent(String.self, forKey: .search),
            limit: try container.decodeIfPresent(Int.self, forKey: .limit) ?? Self.defaultLimit
        )
    }

    static func isValidStatusFilter(_ value: String) -> Bool {
        let lower = value.lowercased()
        if lower.count == 3, let first = lower.first, ("1"..."5").contains(first), lower.hasSuffix("xx") { return true }
        if let code = Int(lower), (100...599).contains(code) { return true }
        return false
    }

    /// Whether a response status passes this filter.
    public func statusMatches(_ code: Int?) -> Bool {
        guard let status else { return true }
        guard let code else { return false }
        let lower = status.lowercased()
        if lower.hasSuffix("xx"), let first = lower.first?.wholeNumberValue { return code / 100 == first }
        return Int(lower) == code
    }
}

public struct GetRequestParams: Codable, Sendable, Hashable {
    public static let defaultMaxBodyBytes = 64 * 1024
    public static let maxMaxBodyBytes = 1024 * 1024

    public var id: String
    public var includeBodies: Bool
    /// Bodies are cut to this many bytes (1 KB...1 MB).
    public var maxBodyBytes: Int

    enum CodingKeys: String, CodingKey {
        case id
        case includeBodies = "include_bodies"
        case maxBodyBytes = "max_body_bytes"
    }

    public init(id: String, includeBodies: Bool = true, maxBodyBytes: Int = defaultMaxBodyBytes) {
        self.id = id
        self.includeBodies = includeBodies
        self.maxBodyBytes = min(max(maxBodyBytes, 1024), Self.maxMaxBodyBytes)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decodeFlexibleID(forKey: .id),
            includeBodies: try container.decodeIfPresent(Bool.self, forKey: .includeBodies) ?? true,
            maxBodyBytes: try container.decodeIfPresent(Int.self, forKey: .maxBodyBytes) ?? Self.defaultMaxBodyBytes
        )
    }
}

/// Where a new rule goes: Sniffer on this Mac, or the owner's paired iPhone.
public enum RuleDevice: String, Codable, Sendable, Hashable {
    case mac
    case iphone
}

public struct CreateMapLocalParams: Codable, Sendable, Hashable {
    public var folder: String
    public var name: String
    public var pattern: String
    public var patternKind: PatternKind
    public var method: String?
    public var status: Int
    public var headers: [HTTPHeader]
    public var body: String
    public var device: RuleDevice

    enum CodingKeys: String, CodingKey {
        case device, folder, name, pattern, method, status, headers, body
        case patternKind = "pattern_kind"
    }

    public init(folder: String, name: String, pattern: String, patternKind: PatternKind = .wildcard, method: String? = nil, status: Int, headers: [HTTPHeader] = [], body: String, device: RuleDevice = .mac) {
        self.folder = folder
        self.name = name
        self.pattern = pattern
        self.patternKind = patternKind
        self.method = method?.uppercased()
        self.status = status
        self.headers = headers
        self.body = body
        self.device = device
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status = try container.decode(Int.self, forKey: .status)
        guard (100...599).contains(status) else {
            throw DecodingError.dataCorruptedError(forKey: .status, in: container, debugDescription: "status must be 100...599")
        }
        self.init(
            folder: try container.decodeNonEmpty(forKey: .folder),
            name: try container.decodeNonEmpty(forKey: .name),
            pattern: try container.decodeNonEmpty(forKey: .pattern),
            patternKind: try container.decodeIfPresent(PatternKind.self, forKey: .patternKind) ?? .wildcard,
            method: try container.decodeIfPresent(String.self, forKey: .method),
            status: status,
            headers: try container.decodeIfPresent([HTTPHeader].self, forKey: .headers) ?? [],
            body: try container.decode(String.self, forKey: .body),
            device: try container.decodeIfPresent(RuleDevice.self, forKey: .device) ?? .mac
        )
    }
}

public struct CreateScriptParams: Codable, Sendable, Hashable {
    public var folder: String
    public var name: String
    public var pattern: String
    public var patternKind: PatternKind
    public var method: String?
    public var source: String
    public var device: RuleDevice

    enum CodingKeys: String, CodingKey {
        case device, folder, name, pattern, method, source
        case patternKind = "pattern_kind"
    }

    public init(folder: String, name: String, pattern: String, patternKind: PatternKind = .wildcard, method: String? = nil, source: String, device: RuleDevice = .mac) {
        self.folder = folder
        self.name = name
        self.pattern = pattern
        self.patternKind = patternKind
        self.method = method?.uppercased()
        self.source = source
        self.device = device
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            folder: try container.decodeNonEmpty(forKey: .folder),
            name: try container.decodeNonEmpty(forKey: .name),
            pattern: try container.decodeNonEmpty(forKey: .pattern),
            patternKind: try container.decodeIfPresent(PatternKind.self, forKey: .patternKind) ?? .wildcard,
            method: try container.decodeIfPresent(String.self, forKey: .method),
            source: try container.decodeNonEmpty(forKey: .source),
            device: try container.decodeIfPresent(RuleDevice.self, forKey: .device) ?? .mac
        )
    }
}

/// Only the fields present change. `status`/`headers`/`body` apply to Map Local rules, `source` to scripts.
/// `method: ""` clears the method filter.
public struct UpdateRuleParams: Codable, Sendable, Hashable {
    public var id: String
    public var folder: String?
    public var name: String?
    public var pattern: String?
    public var patternKind: PatternKind?
    public var method: String?
    public var status: Int?
    public var headers: [HTTPHeader]?
    public var body: String?
    public var source: String?

    enum CodingKeys: String, CodingKey {
        case id, folder, name, pattern, method, status, headers, body, source
        case patternKind = "pattern_kind"
    }

    public init(id: String, folder: String? = nil, name: String? = nil, pattern: String? = nil, patternKind: PatternKind? = nil, method: String? = nil, status: Int? = nil, headers: [HTTPHeader]? = nil, body: String? = nil, source: String? = nil) {
        self.id = id
        self.folder = folder
        self.name = name
        self.pattern = pattern
        self.patternKind = patternKind
        self.method = method?.uppercased()
        self.status = status
        self.headers = headers
        self.body = body
        self.source = source
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status = try container.decodeIfPresent(Int.self, forKey: .status)
        if let status, !(100...599).contains(status) {
            throw DecodingError.dataCorruptedError(forKey: .status, in: container, debugDescription: "status must be 100...599")
        }
        self.init(
            id: try container.decodeFlexibleID(forKey: .id),
            folder: try container.decodeNonEmptyIfPresent(forKey: .folder),
            name: try container.decodeNonEmptyIfPresent(forKey: .name),
            pattern: try container.decodeNonEmptyIfPresent(forKey: .pattern),
            patternKind: try container.decodeIfPresent(PatternKind.self, forKey: .patternKind),
            method: try container.decodeIfPresent(String.self, forKey: .method),
            status: status,
            headers: try container.decodeIfPresent([HTTPHeader].self, forKey: .headers),
            body: try container.decodeIfPresent(String.self, forKey: .body),
            source: try container.decodeNonEmptyIfPresent(forKey: .source)
        )
    }

    /// True when nothing besides `id` is set.
    public var isEmpty: Bool {
        folder == nil && name == nil && pattern == nil && patternKind == nil && method == nil
            && status == nil && headers == nil && body == nil && source == nil
    }
}

public struct RuleIDParams: Codable, Sendable, Hashable {
    public var id: String
    public init(id: String) { self.id = id }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeFlexibleID(forKey: .id)
    }
}

public struct ToggleRuleParams: Codable, Sendable, Hashable {
    public var id: String
    public var enabled: Bool

    public init(id: String, enabled: Bool) {
        self.id = id
        self.enabled = enabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeFlexibleID(forKey: .id)
        enabled = try container.decode(Bool.self, forKey: .enabled)
    }
}

public struct TestScriptParams: Codable, Sendable, Hashable {
    public var source: String
    public var requestId: String

    enum CodingKeys: String, CodingKey {
        case source
        case requestId = "request_id"
    }

    public init(source: String, requestId: String) {
        self.source = source
        self.requestId = requestId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decodeNonEmpty(forKey: .source)
        requestId = try container.decodeFlexibleID(forKey: .requestId)
    }
}

/// For methods without params (`list_rules`, `get_script_api`).
public struct EmptyParams: Codable, Sendable, Hashable {
    public init() {}
}

extension KeyedDecodingContainer {
    /// Accepts `"42"` or `42`.
    func decodeFlexibleID(forKey key: Key) throws -> String {
        if let number = try? decode(Int.self, forKey: key) { return String(number) }
        return try decodeNonEmpty(forKey: key)
    }

    /// Absent or null → nil; present but blank → error (a blank folder/name/pattern/source is never valid).
    func decodeNonEmptyIfPresent(forKey key: Key) throws -> String? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeNonEmpty(forKey: key)
    }

    func decodeNonEmpty(forKey key: Key) throws -> String {
        let value = try decode(String.self, forKey: key)
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "\(key.stringValue) must not be empty")
        }
        return value
    }
}
