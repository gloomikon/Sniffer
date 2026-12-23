import Crypto
import Foundation
import NIOSSL
import Security
import SwiftASN1
import Synchronization
import X509

/// Sniffer's own root CA: signs a leaf certificate per host so decoded HTTPS looks valid to clients
/// that trust the root.
public final class CertificateAuthority: Sendable {
    public enum Failure: Error, LocalizedError {
        case unsupportedHost(String)

        public var errorDescription: String? {
            switch self {
            case .unsupportedHost(let host): "Can't issue a certificate for \(host)"
            }
        }
    }

    /// Leaf certificates stay under Apple's 398-day limit for TLS server certificates.
    static let leafValidity: TimeInterval = 397 * 24 * 3600
    static let rootValidity: TimeInterval = 2 * 365 * 24 * 3600
    private static let cacheLimit = 512

    public let rootCertificate: Certificate
    private let rootKey: Certificate.PrivateKey
    /// One key pair for every leaf: generating a key per host is slow and buys nothing here.
    private let leafKey: P256.Signing.PrivateKey
    private let leafNIOKey: NIOSSLPrivateKey
    private let rootNIOCertificate: NIOSSLCertificate
    private let contexts = Mutex<[String: NIOSSLContext]>([:])

    public init(rootCertificate: Certificate, rootKey: Certificate.PrivateKey) throws {
        self.rootCertificate = rootCertificate
        self.rootKey = rootKey
        self.leafKey = P256.Signing.PrivateKey()
        self.leafNIOKey = try NIOSSLPrivateKey(bytes: Array(leafKey.pemRepresentation.utf8), format: .pem)
        self.rootNIOCertificate = try NIOSSLCertificate(bytes: try Self.derBytes(rootCertificate), format: .der)
    }

    /// A new self-signed root certificate for `key`. `machine` tells apart the roots of several devices.
    public static func makeRootCertificate(
        key: Certificate.PrivateKey,
        machine: String = defaultMachineName,
        now: Date = Date()
    ) throws -> Certificate {
        let name = try DistinguishedName {
            CommonName("Sniffer Root CA (\(machine))")
            OrganizationName("Sniffer")
        }
        let publicKey = key.publicKey
        let extensions = try Certificate.Extensions {
            Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
            Critical(KeyUsage(keyCertSign: true, cRLSign: true))
            SubjectKeyIdentifier(keyIdentifier: keyIdentifier(publicKey))
        }
        return try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: publicKey,
            notValidBefore: now.addingTimeInterval(-3600),
            notValidAfter: now.addingTimeInterval(rootValidity),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: extensions,
            issuerPrivateKey: key
        )
    }

    /// Whether this device trusts certificates signed by this root. Slow: call off the main thread.
    public func isTrustedBySystem() -> Bool {
        let host = "trust-check.sniffer.invalid"
        guard let leaf = try? issueLeaf(for: host),
              let leafBytes = try? Self.derBytes(leaf), let rootBytes = try? Self.derBytes(rootCertificate),
              let leafCertificate = SecCertificateCreateWithData(nil, Data(leafBytes) as CFData),
              let root = SecCertificateCreateWithData(nil, Data(rootBytes) as CFData) else { return false }
        var trust: SecTrust?
        let policy = SecPolicyCreateSSL(true, host as CFString)
        guard SecTrustCreateWithCertificates([leafCertificate, root] as CFArray, policy, &trust) == errSecSuccess,
              let trust else { return false }
        SecTrustSetNetworkFetchAllowed(trust, false)
        return SecTrustEvaluateWithError(trust, nil)
    }

    public static var defaultMachineName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        "iPhone"
        #endif
    }

    /// TLS server context presenting a leaf certificate for `host`, cached per host.
    public func serverContext(for host: String) throws -> NIOSSLContext {
        let host = host.lowercased()
        if let cached = contexts.withLock({ $0[host] }) { return cached }

        let leaf = try issueLeaf(for: host)
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [
                .certificate(try NIOSSLCertificate(bytes: try Self.derBytes(leaf), format: .der)),
                .certificate(rootNIOCertificate),
            ],
            privateKey: .privateKey(leafNIOKey)
        )
        // HTTP/2 is not decoded yet: make clients speak HTTP/1.1 inside the tunnel.
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)

        contexts.withLock { cache in
            if cache.count >= Self.cacheLimit { cache.removeAll(keepingCapacity: true) }
            cache[host] = context
        }
        return context
    }

    func issueLeaf(for host: String, now: Date = Date()) throws -> Certificate {
        let altName: GeneralName
        if let ip = Self.ipAddressBytes(host) {
            altName = .ipAddress(ASN1OctetString(contentBytes: ArraySlice(ip)))
        } else if !host.isEmpty, !host.contains(where: { $0 == "/" || $0 == " " }) {
            altName = .dnsName(host)
        } else {
            throw Failure.unsupportedHost(host)
        }
        let leafPublicKey = Certificate.PublicKey(leafKey.publicKey)
        let extensions = try Certificate.Extensions {
            Critical(BasicConstraints.notCertificateAuthority)
            Critical(KeyUsage(digitalSignature: true))
            try ExtendedKeyUsage([.serverAuth])
            SubjectAlternativeNames([altName])
            SubjectKeyIdentifier(keyIdentifier: Self.keyIdentifier(leafPublicKey))
            AuthorityKeyIdentifier(keyIdentifier: Self.keyIdentifier(rootCertificate.publicKey))
        }
        let subject = try DistinguishedName {
            CommonName(String(host.prefix(64)))
            OrganizationName("Sniffer")
        }
        return try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: leafPublicKey,
            notValidBefore: now.addingTimeInterval(-3600),
            notValidAfter: now.addingTimeInterval(Self.leafValidity),
            issuer: rootCertificate.subject,
            subject: subject,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: extensions,
            issuerPrivateKey: rootKey
        )
    }

    // MARK: - Export

    public var rootPEM: String {
        get throws { try rootCertificate.serializeAsPEM().pemString }
    }

    public var rootDER: [UInt8] {
        get throws { try Self.derBytes(rootCertificate) }
    }

    /// SHA-256 of the root certificate's DER, as simulators' trust stores key it.
    public var rootSHA256: [UInt8] {
        get throws { Array(SHA256.hash(data: try rootDER)) }
    }

    /// SHA-1 of the root certificate's DER as hex: how `security delete-certificate -Z` finds it.
    public var rootSHA1Hex: String {
        get throws { Insecure.SHA1.hash(data: try rootDER).map { String(format: "%02X", $0) }.joined() }
    }

    static func derBytes(_ certificate: Certificate) throws -> [UInt8] {
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return serializer.serializedBytes
    }

    private static func keyIdentifier(_ key: Certificate.PublicKey) -> ArraySlice<UInt8> {
        ArraySlice(Insecure.SHA1.hash(data: key.subjectPublicKeyInfoBytes))
    }

    private static func ipAddressBytes(_ host: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return withUnsafeBytes(of: &v4) { Array($0) }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0) }
        }
        return nil
    }
}

private extension Certificate.PublicKey {
    var subjectPublicKeyInfoBytes: [UInt8] {
        var serializer = DER.Serializer()
        try? serializer.serialize(self)
        return serializer.serializedBytes
    }
}
