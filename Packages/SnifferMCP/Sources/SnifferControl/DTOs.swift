import Foundation

// Results use camelCase keys; tool/method params use snake_case keys (as MCP agents send them).

public struct HTTPHeader: Codable, Sendable, Hashable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

// MARK: - Requests

/// One captured exchange, as shown in a list.
public struct RequestSummary: Codable, Sendable, Hashable {
    public var id: String
    public var method: String
    public var url: String
    public var host: String
    /// Response status; nil while in flight or when the exchange failed.
    public var status: Int?
    public var durationMs: Int?
    /// Response body size in bytes.
    public var size: Int?
    /// «iPhone 17 → MyApp» or a Mac app name.
    public var clientApp: String?
    /// Names of rules that touched this exchange.
    public var ruleBadges: [String]
    public var startedAt: Date

    public init(
        id: String, method: String, url: String, host: String, status: Int? = nil, durationMs: Int? = nil,
        size: Int? = nil, clientApp: String? = nil, ruleBadges: [String] = [], startedAt: Date
    ) {
        self.id = id
        self.method = method
        self.url = url
        self.host = host
        self.status = status
        self.durationMs = durationMs
        self.size = size
        self.clientApp = clientApp
        self.ruleBadges = ruleBadges
        self.startedAt = startedAt
    }
}

/// A body, as text when it is valid UTF-8, otherwise base64.
public struct BodyPayload: Codable, Sendable, Hashable {
    public enum Encoding: String, Codable, Sendable { case text, base64 }

    public var contentType: String?
    /// Full body size in bytes, before truncation.
    public var size: Int
    public var encoding: Encoding
    public var data: String
    public var truncated: Bool

    public init(contentType: String?, size: Int, encoding: Encoding, data: String, truncated: Bool) {
        self.contentType = contentType
        self.size = size
        self.encoding = encoding
        self.data = data
        self.truncated = truncated
    }

    /// Cuts `body` to at most `maxBytes` (on a UTF-8 boundary when it is text) and picks text or base64.
    public init(body: Data, contentType: String?, maxBytes: Int) {
        let limit = max(0, maxBytes)
        var slice = body.prefix(limit)
        let truncated = slice.count < body.count
        var text = String(validating: slice, as: UTF8.self)
        if text == nil, truncated {
            // The cut may have split a multi-byte character: back off up to 3 bytes.
            for _ in 0..<3 where !slice.isEmpty {
                slice = slice.dropLast()
                if let valid = String(validating: slice, as: UTF8.self) {
                    text = valid
                    break
                }
            }
        }
        if let text {
            self.init(contentType: contentType, size: body.count, encoding: .text, data: text, truncated: truncated)
        } else {
            self.init(
                contentType: contentType, size: body.count, encoding: .base64,
                data: body.prefix(limit).base64EncodedString(), truncated: truncated
            )
        }
    }
}

/// One captured exchange in full.
public struct RequestDetail: Codable, Sendable, Hashable {
    public var summary: RequestSummary
    public var requestHeaders: [HTTPHeader]
    public var requestBody: BodyPayload?
    public var responseHeaders: [HTTPHeader]?
    public var responseBody: BodyPayload?
    /// Transport error (TLS failure, upstream refused…), if any.
    public var error: String?

    public init(
        summary: RequestSummary, requestHeaders: [HTTPHeader], requestBody: BodyPayload? = nil,
        responseHeaders: [HTTPHeader]? = nil, responseBody: BodyPayload? = nil, error: String? = nil
    ) {
        self.summary = summary
        self.requestHeaders = requestHeaders
        self.requestBody = requestBody
        self.responseHeaders = responseHeaders
        self.responseBody = responseBody
        self.error = error
    }
}

// MARK: - Rules

public enum RuleKind: String, Codable, Sendable, CaseIterable { case mapLocal, mapRemote, block, script }

/// Map Remote: matching requests go to `destination` (read-only for agents).
public struct MapRemotePayload: Codable, Sendable, Hashable {
    public var destination: String
    public var preservePath: Bool
    public var preserveQuery: Bool

    public init(destination: String, preservePath: Bool, preserveQuery: Bool) {
        self.destination = destination
        self.preservePath = preservePath
        self.preserveQuery = preserveQuery
    }
}

/// Block List: `action` is "respond" (answer with `status`) or "drop" (close the connection).
public struct BlockPayload: Codable, Sendable, Hashable {
    public var action: String
    public var status: Int

    public init(action: String, status: Int) {
        self.action = action
        self.status = status
    }
}
public enum PatternKind: String, Codable, Sendable, CaseIterable { case wildcard, regex }
public enum RuleAuthor: String, Codable, Sendable { case user, agent }

public struct MapLocalPayload: Codable, Sendable, Hashable {
    public var status: Int
    public var headers: [HTTPHeader]
    public var body: String

    public init(status: Int, headers: [HTTPHeader], body: String) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public struct ScriptPayload: Codable, Sendable, Hashable {
    public var source: String
    public init(source: String) { self.source = source }
}

public struct RuleDTO: Codable, Sendable, Hashable {
    public var id: String
    /// Folder name.
    public var folder: String
    public var name: String
    public var enabled: Bool
    public var kind: RuleKind
    /// HTTP method filter; nil matches any.
    public var method: String?
    public var pattern: String
    public var patternKind: PatternKind
    public var createdBy: RuleAuthor
    public var mapLocal: MapLocalPayload?
    public var mapRemote: MapRemotePayload?
    public var block: BlockPayload?
    public var script: ScriptPayload?
    /// Imported from an archive and not reviewed by the owner yet: it doesn't run, agents can't change it.
    public var awaitingReview: Bool?
    /// Set for rules on the paired iPhone.
    public var device: RuleDevice?
    /// iPhone rules: whether the phone has this version yet, and what the owner must do.
    public var delivery: String?

    public init(
        id: String, folder: String, name: String, enabled: Bool, kind: RuleKind, method: String? = nil,
        pattern: String, patternKind: PatternKind, createdBy: RuleAuthor,
        mapLocal: MapLocalPayload? = nil, script: ScriptPayload? = nil
    ) {
        self.id = id
        self.folder = folder
        self.name = name
        self.enabled = enabled
        self.kind = kind
        self.method = method
        self.pattern = pattern
        self.patternKind = patternKind
        self.createdBy = createdBy
        self.mapLocal = mapLocal
        self.script = script
    }
}

public struct RuleFolderDTO: Codable, Sendable, Hashable {
    public var name: String
    public var enabled: Bool
    public var ruleCount: Int

    public init(name: String, enabled: Bool, ruleCount: Int) {
        self.name = name
        self.enabled = enabled
        self.ruleCount = ruleCount
    }
}

public struct PhoneStatusDTO: Codable, Sendable, Hashable {
    public var name: String
    public var connected: Bool
    public var lastSeen: Date?
    /// Agent edits the phone has not received yet.
    public var waitingEdits: Int
    /// Rules work only for these domains (`example.com`, `*.example.com`); the owner adds them on the phone.
    public var decryptedDomains: [String]
    /// Whether toggle_rule may turn iPhone rules on.
    public var agentMayEnableRules: Bool

    public init(name: String, connected: Bool, lastSeen: Date?, waitingEdits: Int, decryptedDomains: [String], agentMayEnableRules: Bool) {
        self.agentMayEnableRules = agentMayEnableRules
        self.name = name
        self.connected = connected
        self.lastSeen = lastSeen
        self.waitingEdits = waitingEdits
        self.decryptedDomains = decryptedDomains
    }
}

/// Result of `list_rules`.
public struct RulesListing: Codable, Sendable, Hashable {
    public var folders: [RuleFolderDTO]
    public var rules: [RuleDTO]
    /// Whether the owner lets agent-made rules be enabled from MCP.
    public var agentMayEnableRules: Bool
    /// Set when an iPhone is paired.
    public var iphone: PhoneStatusDTO?

    public init(folders: [RuleFolderDTO], rules: [RuleDTO], agentMayEnableRules: Bool, iphone: PhoneStatusDTO? = nil) {
        self.iphone = iphone
        self.folders = folders
        self.rules = rules
        self.agentMayEnableRules = agentMayEnableRules
    }
}

// MARK: - Scripts

/// Result of `test_script`: what the script did to the captured exchange.
public struct TestScriptResult: Codable, Sendable, Hashable {
    public enum Outcome: String, Codable, Sendable {
        /// The script left the exchange alone.
        case unchanged
        case modifiedRequest
        case modifiedResponse
        /// The script answered without the server.
        case answered
        case error
        case timedOut
    }

    public var outcome: Outcome
    /// The response after the script ran, if any.
    public var status: Int?
    public var headers: [HTTPHeader]?
    public var body: BodyPayload?
    /// `console.log` output, in order.
    public var logs: [String]
    public var error: String?
    public var durationMs: Int?

    public init(
        outcome: Outcome, status: Int? = nil, headers: [HTTPHeader]? = nil, body: BodyPayload? = nil,
        logs: [String] = [], error: String? = nil, durationMs: Int? = nil
    ) {
        self.outcome = outcome
        self.status = status
        self.headers = headers
        self.body = body
        self.logs = logs
        self.error = error
        self.durationMs = durationMs
    }
}

/// Result of `get_script_api`.
public struct ScriptAPIDoc: Codable, Sendable, Hashable {
    public var text: String
    public init(text: String) { self.text = text }
}

/// Result of `delete_rule`.
public struct DeleteRuleResult: Codable, Sendable, Hashable {
    public var deleted: Bool
    public init(deleted: Bool) { self.deleted = deleted }
}
