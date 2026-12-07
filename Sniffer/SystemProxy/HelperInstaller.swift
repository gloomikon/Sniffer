import AppKit
import Foundation
import Security

enum HelperInstallerError: Error, LocalizedError, Equatable {
    case helperMissingInBundle(String)
    case codeSignature(String)
    case cancelled
    case scriptFailed(String)
    /// Debug builds and builds without the hardened runtime are refused by the helper.
    case notInstalledBuild

    var errorDescription: String? {
        switch self {
        case .helperMissingInBundle(let path): "The helper is missing from the app bundle (\(path))."
        case .codeSignature(let detail): "Cannot read the code signature: \(detail)"
        case .cancelled: "Installation was cancelled."
        case .scriptFailed(let message): "The helper could not be installed: \(message)"
        case .notInstalledBuild: "Install Sniffer with `make install` to use the system proxy."
        }
    }
}

/// Installs the root helper with one administrator prompt (`do shell script … with administrator privileges`).
/// No SMAppService: builds are ad-hoc signed and need no Apple account.
///
/// The script text is built by pure functions (`installScript`, `uninstallScript`, `appleScriptSource`) so it can be
/// unit-tested without running anything.
enum HelperInstaller {
    // MARK: - Running

    /// False for Debug builds and builds without the hardened runtime: the helper refuses them, so the UI
    /// says "Run make install" up front instead of failing after a click.
    static let canInstall: Bool = {
        #if DEBUG
        false
        #else
        (try? currentAppIsHardened()) ?? false
        #endif
    }()

    /// Installs or updates the helper: copies it out of the bundle, pins this exact app build (identifier + cdhash)
    /// as the only allowed caller and (re)loads the launch daemon. Shows one admin prompt.
    @MainActor
    static func install() throws {
        #if DEBUG
        throw HelperInstallerError.notInstalledBuild
        #else
        try installChecked()
        #endif
    }

    @MainActor
    private static func installChecked() throws {
        // The helper refuses callers without the hardened runtime (or with get-task-allow); don't pin one.
        guard try currentAppIsHardened() else { throw HelperInstallerError.notInstalledBuild }
        let helperURL = Bundle.main.bundleURL
            .appending(path: HelperConstants.bundleSubdirectory)
            .appending(path: HelperConstants.label)
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw HelperInstallerError.helperMissingInBundle(helperURL.path)
        }
        let script = try installScript(
            helperSourcePath: helperURL.path,
            // Baked in at build time from the helper this app was built with, never read from the bundle now:
            // a same-user process could have swapped the bundled binary.
            helperRequirement: requirement(
                identifier: HelperConstants.label,
                designatedRequirement: HelperBuildInfo.helperDesignatedRequirement
            ),
            allowedCallerRequirements: [currentAppRequirement()],
            launchdPlist: launchdPlistData()
        )
        try runWithAdministratorPrivileges(script)
    }

    /// Fallback removal with an admin prompt, for when the helper itself does not answer.
    /// Prefer `HelperClient.uninstall()`, which restores proxy settings first without a prompt.
    @MainActor
    static func uninstall() throws {
        try runWithAdministratorPrivileges(uninstallScript())
    }

    @MainActor
    private static func runWithAdministratorPrivileges(_ shellScript: String) throws {
        guard let appleScript = NSAppleScript(source: appleScriptSource(forShellScript: shellScript)) else {
            throw HelperInstallerError.scriptFailed("AppleScript did not compile")
        }
        var errorInfo: NSDictionary?
        appleScript.executeAndReturnError(&errorInfo)
        guard let errorInfo else { return }
        if (errorInfo[NSAppleScript.errorNumber] as? Int) == -128 { throw HelperInstallerError.cancelled }
        throw HelperInstallerError.scriptFailed(errorInfo[NSAppleScript.errorMessage] as? String ?? "unknown error")
    }

    // MARK: - Code signatures

    /// `identifier "<id>" and (<designated requirement>)` for the running app. An ad-hoc designated requirement
    /// is `cdhash H"…"` per architecture slice: no certificate exists, so the cdhash is the only real pin and a
    /// rebuilt app must reinstall the helper.
    static func currentAppRequirement() throws -> String {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            throw HelperInstallerError.codeSignature("SecCodeCopySelf failed")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw HelperInstallerError.codeSignature("SecCodeCopyStaticCode failed")
        }
        return try requirement(for: staticCode)
    }

    /// True when the running app is signed with the hardened runtime and without get-task-allow.
    static func currentAppIsHardened() throws -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            throw HelperInstallerError.codeSignature("SecCodeCopySelf failed")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw HelperInstallerError.codeSignature("SecCodeCopyStaticCode failed")
        }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess, let info = info as? [String: Any] else {
            throw HelperInstallerError.codeSignature("no signing information")
        }
        let codeFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let runtime: UInt32 = 0x10000 // kSecCodeSignatureRuntime
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let debuggable = (entitlements?["com.apple.security.get-task-allow"] as? Bool) == true
        return codeFlags & runtime != 0 && !debuggable
    }

    static func requirementForCode(at url: URL) throws -> String {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            throw HelperInstallerError.codeSignature("cannot open \(url.path)")
        }
        return try requirement(for: staticCode)
    }

    private static func requirement(for staticCode: SecStaticCode) throws -> String {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any],
              let identifier = info[kSecCodeInfoIdentifier as String] as? String
        else { throw HelperInstallerError.codeSignature("no identifier (is the code signed?)") }

        // The designated requirement covers every architecture slice (one cdhash each for a universal binary);
        // kSecCodeInfoUnique alone would pin only one slice and `codesign --verify` checks them all.
        var designated: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &designated) == errSecSuccess, let designated else {
            throw HelperInstallerError.codeSignature("no designated requirement")
        }
        var text: CFString?
        guard SecRequirementCopyString(designated, [], &text) == errSecSuccess, let text else {
            throw HelperInstallerError.codeSignature("designated requirement has no text form")
        }
        return try requirement(identifier: identifier, designatedRequirement: text as String)
    }

    /// Pure: `identifier "<id>" and (<designated>)`. Rejects identifiers that could break out of the quoted literal
    /// and designated requirements that pin nothing (neither a cdhash nor a certificate).
    static func requirement(identifier: String, designatedRequirement: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        guard !identifier.isEmpty, identifier.unicodeScalars.allSatisfy(allowed.contains) else {
            throw HelperInstallerError.codeSignature("unexpected identifier")
        }
        let designated = designatedRequirement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard designated.contains("cdhash H\"") || designated.contains("certificate leaf") else {
            throw HelperInstallerError.codeSignature("designated requirement pins neither a cdhash nor a certificate")
        }
        return "identifier \"\(identifier)\" and (\(designated))"
    }

    // MARK: - Pure script generation

    /// The launchd job: same content as `SnifferHelper/com.gloomikon.sniffer.helper.plist`.
    static func launchdPlistData() throws -> Data {
        let plist: [String: Any] = [
            "Label": HelperConstants.label,
            "Program": HelperConstants.installedBinaryPath,
            "MachServices": [HelperConstants.machServiceName: true],
            "RunAtLoad": true,
            // Relaunch only after a crash (it then restores the saved settings); clean exits stay down.
            "KeepAlive": ["SuccessfulExit": false],
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    static func allowedCallersPlistData(_ requirements: [String]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: requirements, format: .xml, options: 0)
    }

    /// Shell script run as root. Generated files are embedded as base64 (no user-writable temp files to swap),
    /// the copied helper is verified against `helperRequirement` before it replaces the installed one.
    static func installScript(
        helperSourcePath: String,
        helperRequirement: String,
        allowedCallerRequirements: [String],
        launchdPlist: Data
    ) throws -> String {
        let label = HelperConstants.label
        let binary = HelperConstants.installedBinaryPath
        let binaryNew = binary + ".new"
        let daemonPlist = HelperConstants.launchDaemonPlistPath
        let support = HelperConstants.supportDirectoryPath
        let allowed = HelperConstants.allowedCallersPath
        let allowedBase64 = try allowedCallersPlistData(allowedCallerRequirements).base64EncodedString()
        let plistBase64 = launchdPlist.base64EncodedString()
        let q = shellQuote

        return [
            "set -e",
            "umask 022",
            // Stop the old helper first: on SIGTERM it restores the proxy settings it changed.
            "/bin/launchctl bootout system/\(label) 2>/dev/null || true",
            "/bin/mkdir -p /Library/PrivilegedHelperTools",
            "/bin/rm -f \(q(binaryNew))",
            "/usr/bin/install -o root -g wheel -m 0755 \(q(helperSourcePath)) \(q(binaryNew))",
            "/usr/bin/codesign --verify -R \(q("=" + helperRequirement)) \(q(binaryNew)) || { /bin/rm -f \(q(binaryNew)); exit 1; }",
            "/bin/mv -f \(q(binaryNew)) \(q(binary))",
            "/bin/mkdir -p \(q(support))",
            "/usr/sbin/chown root:wheel \(q(support))",
            "/bin/chmod 0755 \(q(support))",
            "/bin/echo \(q(allowedBase64)) | /usr/bin/base64 -D -o \(q(allowed + ".new"))",
            "/usr/sbin/chown root:wheel \(q(allowed + ".new"))",
            "/bin/chmod 0644 \(q(allowed + ".new"))",
            "/bin/mv -f \(q(allowed + ".new")) \(q(allowed))",
            "/bin/echo \(q(plistBase64)) | /usr/bin/base64 -D -o \(q(daemonPlist + ".new"))",
            "/usr/sbin/chown root:wheel \(q(daemonPlist + ".new"))",
            "/bin/chmod 0644 \(q(daemonPlist + ".new"))",
            "/bin/mv -f \(q(daemonPlist + ".new")) \(q(daemonPlist))",
            "/bin/launchctl bootstrap system \(q(daemonPlist))",
        ].joined(separator: "\n")
    }

    /// Fallback removal when the running helper can't be asked (it refuses this build, hangs, or isn't loaded):
    /// unload it, restore saved proxy settings explicitly, and remove the files only if that worked.
    static func uninstallScript() -> String {
        let q = shellQuote
        return [
            "/bin/launchctl bootout system/\(HelperConstants.label) 2>/dev/null || true",
            // bootout's SIGTERM restores in a healthy helper; a hung or unloaded one doesn't. Restore explicitly,
            // and keep every file if that fails: the saved settings and the boot-time recovery are the way back.
            // A helper from before `--restore-and-exit` ignores it and keeps running (it still restores at start):
            // cap it with a timeout and judge by whether the saved file is gone, not by the exit code.
            "if [ -f \(q(HelperConstants.savedProxiesPath)) ]; then "
                + "/usr/bin/perl -e 'alarm 15; exec @ARGV' \(q(HelperConstants.installedBinaryPath)) --restore-and-exit "
                + ">/dev/null 2>&1; fi",
            "if [ -f \(q(HelperConstants.savedProxiesPath)) ]; then "
                + "/bin/launchctl bootstrap system \(q(HelperConstants.launchDaemonPlistPath)) 2>/dev/null; "
                + "echo 'Could not restore the previous proxy settings; the helper was kept.' >&2; exit 1; fi",
            "/bin/rm -f \(q(HelperConstants.launchDaemonPlistPath)) \(q(HelperConstants.installedBinaryPath)) \(q(HelperConstants.allowedCallersPath))",
        ].joined(separator: "\n")
    }

    /// POSIX shell single-quoting: `it's` → `'it'\''s'`.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// AppleScript string literal: escapes backslash, quote and line breaks.
    static func appleScriptStringLiteral(_ value: String) -> String {
        var result = "\""
        // Unicode scalars, not Characters: "\r\n" is one Character and would slip past the cases below.
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    static func appleScriptSource(forShellScript script: String) -> String {
        "do shell script \(appleScriptStringLiteral(script)) with administrator privileges"
    }
}
