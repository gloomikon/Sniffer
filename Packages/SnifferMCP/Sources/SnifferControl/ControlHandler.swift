import Foundation

/// App-side implementation of the control methods. Called concurrently, off the main actor.
///
/// Everything returned here goes to an AI agent's model provider: mask it with `SecretMasker`
/// unless the owner turned on «Show secrets to agent».
public protocol ControlHandler: Sendable {
    /// - Parameters:
    ///   - method: one of `ControlMethod` raw values (unknown names should throw `ControlError.methodNotFound`).
    ///   - params: the request params, `.null` when absent. Decode with `params.decode(as:)`.
    /// - Returns: the result payload (build it with `JSONValue(encoding:)` from a DTO).
    func handle(method: String, params: JSONValue) async throws -> JSONValue
}

/// Errors a `ControlHandler` throws to send a meaningful JSON-RPC error back to the agent.
/// Any other error becomes an internal error carrying its description.
public enum ControlError: Error, Sendable, Hashable {
    case methodNotFound(String)
    case invalidParams(String)
    /// The app declined, e.g. «Enabling agent rules is off in Sniffer → Settings».
    case refused(String)
    case notFound(String)
    case internalError(String)

    public var rpcError: RPCError {
        switch self {
        case .methodNotFound(let method): .methodNotFound(method)
        case .invalidParams(let message): .invalidParams(message)
        case .refused(let message): RPCError(code: RPCError.refusedCode, message: message)
        case .notFound(let message): RPCError(code: RPCError.notFoundCode, message: message)
        case .internalError(let message): .internalError(message)
        }
    }
}

/// Method names on the control socket. They match the MCP tool names one to one.
public enum ControlMethod: String, Sendable, CaseIterable {
    case listRequests = "list_requests"
    case getRequest = "get_request"
    case listRules = "list_rules"
    case createMapLocal = "create_map_local"
    case createScript = "create_script"
    case updateRule = "update_rule"
    case deleteRule = "delete_rule"
    case toggleRule = "toggle_rule"
    case testScript = "test_script"
    case getScriptAPI = "get_script_api"
}

/// The control socket location.
public enum ControlPaths {
    /// `~/Library/Application Support/Sniffer/control/control.sock`
    public static var defaultSocketPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return home + "/Library/Application Support/Sniffer/control/control.sock"
    }
}

public enum ControlLimits {
    /// Largest single message (one JSON line) accepted on the control socket, in either direction.
    public static let maxMessageBytes = 8 * 1024 * 1024
    /// Unix socket paths are limited to `sizeof(sockaddr_un.sun_path) - 1` bytes.
    public static let maxSocketPathBytes = 103
}
