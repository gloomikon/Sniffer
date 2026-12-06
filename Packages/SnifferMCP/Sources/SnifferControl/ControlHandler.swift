import Foundation

/// App-side implementation of the control methods. Called concurrently, off the main actor
/// (at most 8 requests in flight per connection).
///
/// Contract the app must follow — the agent is untrusted, and captured traffic may carry prompt injection:
/// - **Masking.** Everything returned goes to the agent's model provider. Unless the owner turned on
///   «Show secrets to agent», pass every result through `SecretMasker` (`mask(_:)` for DTOs, and
///   `BodyPayload(body:contentType:maxBytes:masker:)` so bodies are masked before they are cut).
/// - **`test_script`** runs on a *masked copy* of the captured request/response when masking is on,
///   so a script cannot echo real secrets back through its result or `console.log`. Mask its result too.
/// - **Agent rules start disabled.** `create_map_local` / `create_script` create rules with
///   `enabled = false`, `createdBy = .agent`.
/// - **`toggle_rule` enabling** is refused (`ControlError.refused`) unless the owner allowed agents to
///   enable rules (`agentMayEnableRules`). Disabling an agent rule is always allowed.
/// - **`update_rule`** that changes `source`, `pattern`, `pattern_kind`, `method`, `status`, `headers` or
///   `body` of an enabled rule re-disables it unless `agentMayEnableRules`. Reject values that contain a
///   mask placeholder (`SecretMasker.isMasked`).
/// - **Owner rules are read-only to the agent**: `update_rule`, `delete_rule` and `toggle_rule` (either way)
///   on a rule with `createdBy == .user` throw `ControlError.refused`.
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

/// The control socket location. Debug builds keep their own folder (`Sniffer Debug`), like rules and the CA,
/// so a Debug and a Release app never share one socket.
public enum ControlPaths {
    /// `~/Library/Application Support/Sniffer/control/control.sock`
    public static var defaultSocketPath: String { socketPath(debug: false) }

    public static func socketPath(debug: Bool) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folder = debug ? "Sniffer Debug" : "Sniffer"
        return home + "/Library/Application Support/\(folder)/control/control.sock"
    }

    /// For `sniffer-mcp` inside an app bundle: the socket of the app it ships in (Debug or Release).
    public static func socketPathForEnclosingApp(executable: URL) -> String {
        let info = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        let identifier = (NSDictionary(contentsOf: info)?["CFBundleIdentifier"] as? String) ?? ""
        return socketPath(debug: identifier.hasSuffix(".debug"))
    }
}

public enum ControlLimits {
    /// Largest single message (one JSON line) accepted on the control socket, in either direction.
    public static let maxMessageBytes = 8 * 1024 * 1024
    /// Unix socket paths are limited to `sizeof(sockaddr_un.sun_path) - 1` bytes.
    public static let maxSocketPathBytes = 103
}
