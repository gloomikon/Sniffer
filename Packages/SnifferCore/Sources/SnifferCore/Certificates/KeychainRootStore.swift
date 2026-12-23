import Foundation
import Security
import X509

/// Keeps Sniffer's root CA: the private key in the login Keychain (non-extractable, signs in place; on iOS in
/// the Secure Enclave),
/// the public certificate as a PEM file next to the app's other data.
public enum KeychainRootStore {
    public enum Failure: Error, LocalizedError {
        case keychain(String)
        case notCreated

        public var errorDescription: String? {
            switch self {
            case .notCreated: "The Sniffer root certificate has not been created yet."
            case .keychain(let message): "Keychain: \(message)"
            }
        }
    }

    /// Renew the root certificate (same key) this long before it expires.
    private static let renewalMargin: TimeInterval = 30 * 24 * 3600

    /// Loads the CA, creating the key and certificate on first use. Signs one throwaway leaf so a Keychain
    /// access prompt (after the app was rebuilt) shows up now rather than in the middle of traffic.
    /// Blocking: call off the main thread.
    /// - Parameters:
    ///   - accessGroup: iOS only: the Keychain group the app shares with its network extension.
    ///   - machine: the device's name, shown in the certificate's name.
    public static func loadOrCreate(
        tag: String,
        certificateFile: URL,
        accessGroup: String? = nil,
        machine: String = CertificateAuthority.defaultMachineName
    ) throws -> CertificateAuthority {
        let secKey = try existingKey(tag: tag, accessGroup: accessGroup) ?? createKey(tag: tag, accessGroup: accessGroup)
        let key = try Certificate.PrivateKey(secKey)

        var certificate: Certificate?
        if let pem = try? String(contentsOf: certificateFile, encoding: .utf8),
           let stored = try? Certificate(pemEncoded: pem),
           stored.publicKey == key.publicKey,
           stored.notValidAfter > Date().addingTimeInterval(renewalMargin) {
            certificate = stored
        }
        if certificate == nil {
            let fresh = try CertificateAuthority.makeRootCertificate(key: key, machine: machine)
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

    /// Loads a CA made earlier by `loadOrCreate` and never creates or renews anything. For a second process
    /// (the iOS network extension): two processes creating roots would leave the device trusting the wrong one.
    public static func load(tag: String, certificateFile: URL, accessGroup: String? = nil) throws -> CertificateAuthority {
        guard let secKey = try existingKey(tag: tag, accessGroup: accessGroup) else { throw Failure.notCreated }
        let key = try Certificate.PrivateKey(secKey)
        let certificate = try Certificate(pemEncoded: String(contentsOf: certificateFile, encoding: .utf8))
        guard certificate.publicKey == key.publicKey else { throw Failure.notCreated }
        let authority = try CertificateAuthority(rootCertificate: certificate, rootKey: key)
        _ = try authority.issueLeaf(for: "warm-up.sniffer.invalid")
        return authority
    }

    /// Deletes the key and the certificate file. Every place the old root was installed must drop it too.
    public static func delete(tag: String, certificateFile: URL, accessGroup: String? = nil) {
        SecItemDelete(keyQuery(tag: tag, accessGroup: accessGroup) as CFDictionary)
        try? FileManager.default.removeItem(at: certificateFile)
    }

    private static func keyQuery(tag: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    private static func existingKey(tag: String, accessGroup: String?) throws -> SecKey? {
        var query = keyQuery(tag: tag, accessGroup: accessGroup)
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

    private static func createKey(tag: String, accessGroup: String?) throws -> SecKey {
        var keyAttributes: [String: Any] = [
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrLabel as String: "Sniffer Root CA key",
        ]
        if let accessGroup { keyAttributes[kSecAttrAccessGroup as String] = accessGroup }
        #if os(iOS)
        // The extension signs while the phone is locked, and can't show a prompt.
        var accessError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &accessError
        ) else {
            throw Failure.keychain(accessError.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "access control")
        }
        keyAttributes[kSecAttrAccessControl as String] = access
        #else
        keyAttributes[kSecAttrIsExtractable as String] = false
        #endif
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: keyAttributes,
        ]
        #if os(iOS)
        // `kSecAttrIsExtractable` is macOS only; the Secure Enclave is what keeps the key from being read out.
        attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
        #endif
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let message = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "could not create the key"
            throw Failure.keychain(message)
        }
        return key
    }
}
