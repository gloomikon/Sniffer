import Foundation
import Security

/// Trust for Sniffer's root on this Mac (user domain, SSL only). Optional: simulators don't need it;
/// Mac apps (Safari, curl, Mac Catalyst builds) do. Adding asks for the user's password.
nonisolated enum MacTrust {
    enum Failure: Error, LocalizedError {
        case command(String)

        var errorDescription: String? {
            switch self {
            case .command(let message): message
            }
        }
    }

    static func isTrusted(certificateDER: [UInt8]) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, Data(certificateDER) as CFData) else { return false }
        var settings: CFArray?
        return SecTrustSettingsCopyTrustSettings(certificate, .user, &settings) == errSecSuccess
    }

    /// Adds the certificate to the login keychain, trusted as a root for SSL only. Shows the system password prompt.
    static func trust(pemFile: URL) throws {
        try security([
            "add-trusted-cert", "-r", "trustRoot", "-p", "ssl",
            "-k", NSHomeDirectory() + "/Library/Keychains/login.keychain-db",
            pemFile.path,
        ])
    }

    /// Drops the trust setting and the certificate itself.
    static func untrust(pemFile: URL, sha1Hex: String) throws {
        try security(["remove-trusted-cert", pemFile.path])
        try? security(["delete-certificate", "-Z", sha1Hex])
    }

    private static func security(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let err = Pipe()
        process.standardError = err
        process.standardOutput = Pipe()
        try process.run()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.command(message.isEmpty ? "security \(arguments.first ?? "") failed" : message)
        }
    }
}
