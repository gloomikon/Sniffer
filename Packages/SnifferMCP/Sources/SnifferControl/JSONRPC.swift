import Foundation

/// A JSON-RPC 2.0 request or notification (no `id`).
public struct RPCRequest: Codable, Sendable, Hashable {
    public var jsonrpc: String
    public var id: JSONValue?
    public var method: String
    public var params: JSONValue?

    public init(id: JSONValue?, method: String, params: JSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }

    public var isNotification: Bool { id == nil }
}

/// A JSON-RPC 2.0 error object.
public struct RPCError: Codable, Sendable, Hashable, Error {
    public var code: Int
    public var message: String
    public var data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static let parseErrorCode = -32700
    public static let invalidRequestCode = -32600
    public static let methodNotFoundCode = -32601
    public static let invalidParamsCode = -32602
    public static let internalErrorCode = -32603
    /// Server-defined: the app refused the action (e.g. enabling a rule without the owner's permission).
    public static let refusedCode = -32001
    /// Server-defined: no such request/rule/folder.
    public static let notFoundCode = -32002
    /// Server-defined: too many concurrent requests on one connection.
    public static let tooManyRequestsCode = -32003

    public static func parseError(_ message: String = "Parse error") -> RPCError { .init(code: parseErrorCode, message: message) }
    public static func invalidRequest(_ message: String = "Invalid request") -> RPCError { .init(code: invalidRequestCode, message: message) }
    public static func methodNotFound(_ method: String) -> RPCError { .init(code: methodNotFoundCode, message: "Method not found: \(method)") }
    public static func invalidParams(_ message: String) -> RPCError { .init(code: invalidParamsCode, message: message) }
    public static func internalError(_ message: String) -> RPCError { .init(code: internalErrorCode, message: message) }
}

/// A JSON-RPC 2.0 response: exactly one of `result` / `error`.
public struct RPCResponse: Sendable, Hashable {
    public var id: JSONValue
    public var outcome: Result<JSONValue, RPCError>

    public init(id: JSONValue, result: JSONValue) {
        self.id = id
        self.outcome = .success(result)
    }

    public init(id: JSONValue, error: RPCError) {
        self.id = id
        self.outcome = .failure(error)
    }
}

extension RPCResponse: Codable {
    private enum CodingKeys: String, CodingKey { case jsonrpc, id, result, error }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(String.self, forKey: .jsonrpc) == "2.0" else {
            throw DecodingError.dataCorruptedError(forKey: .jsonrpc, in: container, debugDescription: "jsonrpc must be 2.0")
        }
        id = try container.decodeIfPresent(JSONValue.self, forKey: .id) ?? .null
        if let error = try container.decodeIfPresent(RPCError.self, forKey: .error) {
            outcome = .failure(error)
        } else if container.contains(.result) {
            outcome = .success(try container.decode(JSONValue.self, forKey: .result))
        } else {
            throw DecodingError.dataCorruptedError(forKey: .result, in: container, debugDescription: "Response has neither result nor error")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("2.0", forKey: .jsonrpc)
        try container.encode(id, forKey: .id)
        switch outcome {
        case .success(let result): try container.encode(result, forKey: .result)
        case .failure(let error): try container.encode(error, forKey: .error)
        }
    }
}

enum RPCLine {
    /// Encodes a message as one line of compact JSON terminated by `\n`.
    static func encode(_ value: some Encodable) throws -> Data {
        var data = try ControlCoding.makeEncoder().encode(value)
        data.append(0x0A)
        return data
    }
}
