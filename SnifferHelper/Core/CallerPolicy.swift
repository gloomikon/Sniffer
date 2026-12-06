import Foundation

/// Signature properties a caller must have besides matching the pinned requirement: hardened runtime on
/// (no code injection into the app that drives a root helper) and no `get-task-allow` (no debugger attach).
nonisolated enum CallerPolicy {
    /// `kSecCodeSignatureRuntime` / CS_RUNTIME.
    static let runtimeFlag: UInt32 = 0x10000
    static let getTaskAllow = "com.apple.security.get-task-allow"

    static func isAcceptable(codeFlags: UInt32, entitlements: [String: Any]?) -> Bool {
        guard codeFlags & runtimeFlag != 0 else { return false }
        if let value = entitlements?[getTaskAllow] as? Bool, value { return false }
        if let value = entitlements?[getTaskAllow] as? NSNumber, value.boolValue { return false }
        return true
    }
}
