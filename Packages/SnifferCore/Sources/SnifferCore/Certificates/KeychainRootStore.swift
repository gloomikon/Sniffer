import Foundation
import Security
import X509

/// Keeps Sniffer's root CA: the private key in the login Keychain (non-extractable, signs in place),
/// the public certificate as a PEM file next to the app's other data.
public enum KeychainRootStore {
    public enum Failure: Error, LocalizedError {
        case keychain(String)

        public var errorDescription: String? {
            switch self {
            case .keychain(let message): "Keychain: \(message)"
            }
        }
    }

    /// Renew the root certificate (same key) this long before it expires.
    private static let renewalMargin: TimeInterval = 30 * 24 * 3600

    /// Loads the CA, creating the key and certificate on first use. Signs one throwaway leaf so a Keychain
    /// access prompt (after the app was rebuilt) shows up now rather than in the middle of traffic.
    /// Blocking: call off the main thread.
    public static func loadOrCreate(tag: String, certificateFile: URL) throws -> CertificateAuthority {
        let secKey = try existingKey(tag: tag) ?? createKey(tag: tag)
        let key = try Certificate.PrivateKey(secKey)

        var certificate: Certificate?
        if let pem = try? String(contentsOf: certificateFile, encoding: .utf8),
           let stored = try? Certificate(pemEncoded: pem),
           stored.publicKey == key.publicKey,
           stored.notValidAfter > Date().addingTimeInterval(renewalMargin) {
            certificate = stored
        }
        if certificate == nil {
            let fresh = try CertificateAuthority.makeRootCertificate(key: key)
            try FileManager.default.createDirectory(
                at: certificateFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fresh.serializeAsPEM().pemString.write(to: certificateFile, atomically: true, encoding: .utf8)
            certificate = fresh
        }
        let authority = try CertificateAuthority(rootCertificate: certificate!, rootKey: key)
        _ = try authority.issueLeaf(for: "warm-up.sniffer.invalid")
        return authority
    }

    /// Deletes the key and the certificate file. Every place the old root was installed must drop it too.
    public static func delete(tag: String, certificateFile: URL) {
        SecItemDelete(keyQuery(tag: tag) as CFDictionary)
        try? FileManager.default.removeItem(at: certificateFile)
    }

    private static func keyQuery(tag: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
    }

    private static func existingKey(tag: String) throws -> SecKey? {
        var query = keyQuery(tag: tag)
        query[kSecReturnRef as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let result, CFGetTypeID(result) == SecKeyGetTypeID() else { return nil }
            return (result as! SecKey)
        case errSecItemNotFound:
            return nil
        default:
            throw Failure.keychain(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")
        }
    }

    private static func createKey(tag: String) throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: Data(tag.utf8),
                kSecAttrIsExtractable as String: false,
                kSecAttrLabel as String: "Sniffer Root CA key",
            ] as [String: Any],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let message = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "could not create the key"
            throw Failure.keychain(message)
        }
        return key
    }
}
