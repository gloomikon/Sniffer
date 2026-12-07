import Foundation
import Security
import Testing
@testable import Sniffer

// Only the generated text is tested: nothing here runs a script or asks for a password.
struct HelperInstallerTests {
    @Test(arguments: [
        ("plain", "'plain'"),
        ("/Applications/Sniffer.app", "'/Applications/Sniffer.app'"),
        ("it's", "'it'\\''s'"),
        ("a b; rm -rf / $(x) `y` \"z\"", "'a b; rm -rf / $(x) `y` \"z\"'"),
        ("''", "''\\'''\\'''"),
        ("", "''"),
    ])
    func shellQuote(input: String, expected: String) {
        #expect(HelperInstaller.shellQuote(input) == expected)
    }

    @Test func shellQuoteSurvivesRealShell() throws {
        // Round trip through /bin/sh's own parser with printf only: proves the quoting, runs nothing privileged.
        let nasty = "/tmp/it's a \"dir\"; $(echo injected) `echo injected` \\ \n end"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s' \(HelperInstaller.shellQuote(nasty))"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(output == nasty)
    }

    @Test func appleScriptLiteralEscapes() {
        #expect(HelperInstaller.appleScriptStringLiteral(#"a"b\c"#) == #""a\"b\\c""#)
        #expect(HelperInstaller.appleScriptStringLiteral("x\ny\r\nz\t") == #""x\ny\r\nz\t""#)
        #expect(HelperInstaller.appleScriptSource(forShellScript: "echo 'hi'")
            == #"do shell script "echo 'hi'" with administrator privileges"#)
    }

    @Test func requirementPinsIdentifierAndDesignatedCDHashes() throws {
        let designated = #"cdhash H"5972668034996603bd2e6e25101637a8c66b7b3d" or cdhash H"db62b317a7ef52a60f4cd068192377762d98df07""#
        let requirement = try HelperInstaller.requirement(identifier: "com.gloomikon.sniffer", designatedRequirement: designated)
        #expect(requirement == #"identifier "com.gloomikon.sniffer" and (cdhash H"5972668034996603bd2e6e25101637a8c66b7b3d" or cdhash H"db62b317a7ef52a60f4cd068192377762d98df07")"#)
        // Must parse as a code requirement.
        var parsed: SecRequirement?
        #expect(SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess)

        #expect(throws: HelperInstallerError.self) {
            try HelperInstaller.requirement(identifier: #"x" or anchor apple"#, designatedRequirement: designated)
        }
        #expect(throws: HelperInstallerError.self) {
            try HelperInstaller.requirement(identifier: "com.x", designatedRequirement: #"identifier "com.x""#)
        }
    }

    @Test func installScriptQuotesPathsAndVerifiesHelper() throws {
        let source = "/Users/o'neil/My Apps/Sniffer.app/Contents/Library/LaunchServices/com.gloomikon.sniffer.helper"
        let helperRequirement = #"identifier "com.gloomikon.sniffer.helper" and cdhash H"aa""#
        let appRequirement = #"identifier "com.gloomikon.sniffer" and cdhash H"bb""#
        let script = try HelperInstaller.installScript(
            helperSourcePath: source,
            helperRequirement: helperRequirement,
            allowedCallerRequirements: [appRequirement],
            launchdPlist: HelperInstaller.launchdPlistData()
        )
        let lines = script.components(separatedBy: "\n")

        #expect(lines.first == "set -e")
        #expect(script.contains(HelperInstaller.shellQuote(source)))
        #expect(!script.contains("'\(source)'")) // the raw path would end the quote at o'
        #expect(script.contains("/usr/bin/codesign --verify -R \(HelperInstaller.shellQuote("=" + helperRequirement))"))
        #expect(script.contains("'/Library/Application Support/Sniffer'"))
        #expect(script.contains("-m 0755"))
        #expect(script.contains("/bin/chmod 0644 '/Library/LaunchDaemons/com.gloomikon.sniffer.helper.plist.new'"))

        // Old job is stopped before files change; new job is loaded last.
        let bootout = try #require(lines.firstIndex { $0.hasPrefix("/bin/launchctl bootout") })
        let install = try #require(lines.firstIndex { $0.hasPrefix("/usr/bin/install") })
        #expect(bootout < install)
        #expect(lines.last == "/bin/launchctl bootstrap system '/Library/LaunchDaemons/com.gloomikon.sniffer.helper.plist'")

        // The allow-list is embedded (base64), not read from a user-writable temp file.
        let allowedLine = try #require(lines.first { $0.contains("helper-allowed.plist.new") && $0.hasPrefix("/bin/echo") })
        let base64 = allowedLine.components(separatedBy: "'")[1]
        let data = try #require(Data(base64Encoded: base64))
        let decoded = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        #expect(decoded == [appRequirement])

        // The whole script survives AppleScript literal escaping.
        let source2 = HelperInstaller.appleScriptSource(forShellScript: script)
        #expect(source2.hasPrefix("do shell script \"set -e\\n"))
        #expect(!source2.contains("\n"))
    }

    @Test func uninstallScriptStopsJobAndRemovesFiles() {
        let script = HelperInstaller.uninstallScript()
        #expect(script.hasPrefix("/bin/launchctl bootout system/com.gloomikon.sniffer.helper"))
        #expect(script.contains("'/Library/PrivilegedHelperTools/com.gloomikon.sniffer.helper'"))
        #expect(script.contains("'/Library/LaunchDaemons/com.gloomikon.sniffer.helper.plist'"))
        #expect(script.contains("'/Library/Application Support/Sniffer/helper-allowed.plist'"))
        // The saved settings are restored explicitly and never deleted by the script; files go only after that.
        #expect(script.contains("/usr/bin/perl -e 'alarm 15; exec @ARGV' '/Library/PrivilegedHelperTools/com.gloomikon.sniffer.helper' --restore-and-exit"))
        #expect(script.contains("then /bin/launchctl bootstrap system '/Library/LaunchDaemons/com.gloomikon.sniffer.helper.plist'"))
        #expect(!script.contains("rm -f '/Library/Application Support/Sniffer/helper-saved-proxies.plist'"))
        let restore = script.range(of: "--restore-and-exit")!.lowerBound
        let remove = script.range(of: "/bin/rm -f")!.lowerBound
        #expect(restore < remove)
    }

    @Test func generatedLaunchdPlistMatchesRepoFile() throws {
        // The repo file is copied into the app bundle; reading it from there avoids a macOS
        // "access your Documents folder" prompt that would hang the test host.
        let repoFile = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchServices/com.gloomikon.sniffer.helper.plist")
        let fromRepo = try PropertyListSerialization.propertyList(from: Data(contentsOf: repoFile), format: nil) as? NSDictionary
        let generated = try PropertyListSerialization.propertyList(from: HelperInstaller.launchdPlistData(), format: nil) as? NSDictionary
        #expect(fromRepo != nil)
        #expect(fromRepo == generated)
        #expect((generated?["KeepAlive"] as? NSDictionary)?["SuccessfulExit"] as? Bool == false)
        #expect(generated?["RunAtLoad"] as? Bool == true)
    }

    @Test func runningAppHasPinnableSignature() throws {
        // The test host is the ad-hoc signed app: its requirement must be identifier + cdhash.
        let requirement = try HelperInstaller.currentAppRequirement()
        #expect(requirement.hasPrefix("identifier \"com.gloomikon.sniffer"))
        #expect(requirement.contains("and (cdhash H\""))
        // And the running test host satisfies it, exactly as the helper will check it.
        var code: SecCode?
        #expect(SecCodeCopySelf([], &code) == errSecSuccess)
        var parsed: SecRequirement?
        #expect(SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess)
        if let code, let parsed { #expect(SecCodeCheckValidity(code, [], parsed) == errSecSuccess) }
    }

    @Test func bundledHelperSatisfiesItsOwnRequirementUnderCodesign() throws {
        // Same check the install script runs as root, here on the unprivileged bundled copy (read-only).
        let helper = Bundle.main.bundleURL
            .appending(path: HelperConstants.bundleSubdirectory)
            .appending(path: HelperConstants.label)
        let requirement = try HelperInstaller.requirementForCode(at: helper)
        #expect(requirement.hasPrefix(#"identifier "com.gloomikon.sniffer.helper" and ("#))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "-R", "=" + requirement, helper.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func buildTimePinMatchesBundledHelper() throws {
        // The requirement compiled into the app (HelperBuildInfo) must accept the helper shipped in the bundle,
        // exactly as the install script checks it with codesign (read-only here).
        let requirement = try HelperInstaller.requirement(
            identifier: HelperConstants.label,
            designatedRequirement: HelperBuildInfo.helperDesignatedRequirement
        )
        let helper = Bundle.main.bundleURL
            .appending(path: HelperConstants.bundleSubdirectory)
            .appending(path: HelperConstants.label)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "-R", "=" + requirement, helper.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test @MainActor func debugBuildRefusesToInstall() {
        // Tests run against the Debug app: no hardened runtime, so it must refuse before any prompt.
        #expect(throws: HelperInstallerError.notInstalledBuild) { try HelperInstaller.install() }
        #expect(HelperInstallerError.notInstalledBuild.errorDescription == "Install Sniffer with `make install` to use the system proxy.")
    }
}
