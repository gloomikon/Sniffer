import Foundation
import Security
import SystemConfiguration
import os

/// Decides whether an XPC caller may talk to the helper: its code signature (looked up by audit token, never by
/// PID or path) must satisfy one of the requirements in the root-owned allow-list written at install time.
/// Ad-hoc builds have no certificate, so those requirements pin the app's cdhash.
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

    /// One requirement that accepts any of the allowed ones.
    static func combinedRequirement(_ requirements: [String]) -> String {
        requirements.map { "(\($0))" }.joined(separator: " or ")
    }

    static func auditToken(of connection: NSXPCConnection) -> audit_token_t? {
        // `auditToken` is not public API, but it is the documented-by-practice way to get the token from NSXPC.
        guard let value = connection.value(forKey: "auditToken") as? NSValue else { return nil }
        var token = audit_token_t()
        value.getValue(&token, size: MemoryLayout<audit_token_t>.size)
        return token
    }

    static func isAllowed(_ connection: NSXPCConnection, requirements: [String]) -> Bool {
        guard !requirements.isEmpty, var token = auditToken(of: connection) else { return false }

        let tokenData = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            log.error("Cannot resolve caller code from audit token")
            return false
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(combinedRequirement(requirements) as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else {
            log.error("Allow-list requirement does not parse")
            return false
        }
        guard SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            log.error("Caller does not satisfy the pinned requirement")
            return false
        }
        guard callerIsConsoleUser(connection) else {
            log.error("Caller is not the console user")
            return false
        }
        return true
    }

    static func pid(of connection: NSXPCConnection) -> pid_t {
        if let token = auditToken(of: connection) {
            return audit_token_to_pid(token)
        }
        return connection.processIdentifier
    }

    private static func callerIsConsoleUser(_ connection: NSXPCConnection) -> Bool {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil else { return false }
        return connection.effectiveUserIdentifier == uid
    }
}
