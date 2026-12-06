import Foundation
import Security
import SystemConfiguration
import os

/// Decides whether an XPC caller may talk to the helper.
///
/// Primary check: `NSXPCConnection.setCodeSigningRequirement` with the root-owned allow-list, set before `resume()`;
/// XPC then enforces it on every message using the audit token. Ad-hoc builds have no certificate, so the
/// requirements pin the app's cdhash.
///
/// Secondary check at accept time (`isAcceptable`): the caller's signature has the hardened runtime and no
/// `get-task-allow`, and the caller runs as the console user.
enum CallerVerifier {
    private static let log = Logger(subsystem: HelperConstants.label, category: "caller")

    /// Requirement strings from the allow-list. Empty when the file is missing, not root-owned or writable by others.
    static func allowedRequirements(path: String = HelperConstants.allowedCallersPath) -> [String] {
        var info = stat()
        guard lstat(path, &info) == 0 else { return [] }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == 0, (info.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            log.error("Allow-list is not a root-owned regular file; rejecting all callers")
            return []
        }
        guard let data = FileManager.default.contents(atPath: path),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        else { return [] }
        return list.filter { !$0.isEmpty }
    }

    /// One requirement that accepts any of the allowed ones; nil when it does not parse.
    static func combinedRequirement(_ requirements: [String]) -> String? {
        guard !requirements.isEmpty else { return nil }
        let combined = requirements.map { "(\($0))" }.joined(separator: " or ")
        var parsed: SecRequirement?
        guard SecRequirementCreateWithString(combined as CFString, [], &parsed) == errSecSuccess, parsed != nil else {
            return nil
        }
        return combined
    }

    static func isAcceptable(_ connection: NSXPCConnection, requirement: String) -> Bool {
        guard let code = guestCode(of: connection) else {
            log.error("Cannot resolve caller code")
            return false
        }
        var parsed: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess, let parsed,
              SecCodeCheckValidity(code, [], parsed) == errSecSuccess
        else {
            log.error("Caller does not satisfy the pinned requirement")
            return false
        }
        // A SecCode is a SecStaticCode in the C API; Swift keeps them as separate types.
        let staticCode = unsafeBitCast(code, to: SecStaticCode.self)
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation | kSecCSDynamicInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let info = info as? [String: Any]
        else {
            log.error("Cannot read caller signing information")
            return false
        }
        let codeFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        guard CallerPolicy.isAcceptable(codeFlags: codeFlags, entitlements: entitlements) else {
            log.error("Caller lacks the hardened runtime or allows debugging")
            return false
        }
        guard callerIsConsoleUser(connection) else {
            log.error("Caller is not the console user")
            return false
        }
        return true
    }

    /// The caller's code, by audit token when NSXPCConnection exposes it (not public API), else by pid.
    /// The pid lookup is racy on its own; the per-message requirement check above is what binds the caller.
    private static func guestCode(of connection: NSXPCConnection) -> SecCode? {
        var attributes: [CFString: Any] = [kSecGuestAttributePid: connection.processIdentifier]
        if connection.responds(to: NSSelectorFromString("auditToken")),
           let value = connection.value(forKey: "auditToken") as? NSValue {
            var token = audit_token_t()
            value.getValue(&token, size: MemoryLayout<audit_token_t>.size)
            attributes = [kSecGuestAttributeAudit: Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)]
        }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static func callerIsConsoleUser(_ connection: NSXPCConnection) -> Bool {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil else { return false }
        return connection.effectiveUserIdentifier == uid
    }
}
