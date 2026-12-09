import Foundation
import Observation
import SnifferCore

/// Sniffer's root CA as the app sees it: loading it, where it is installed, and the decode list.
@Observable
final class CertificateController {
    enum Status: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private(set) var status = Status.loading
    private(set) var authority: CertificateAuthority?
    private(set) var simulators: [SimulatorTrust.Device] = []
    private(set) var installedSimulators: Set<String> = []
    private(set) var trustedOnMac = false
    /// Device id (or "mac") of an install/remove in progress.
    private(set) var busy: Set<String> = []
    var lastError: String?
    /// Only the newest refresh may write its result: an older, slower one would show stale states.
    private var refreshGeneration = 0

    var policy: DecodePolicy {
        didSet {
            savePolicy()
            onPolicyChange?(policy)
        }
    }

    /// The proxy re-reads the policy through this.
    var onPolicyChange: ((DecodePolicy) -> Void)?
    var onAuthorityReady: ((CertificateAuthority) -> Void)?

    private static let policyKey = "decodePolicy"

    /// Debug builds keep their own CA, so a development build never touches the installed app's key.
    nonisolated static var keychainTag: String {
        #if DEBUG
        "com.gloomikon.sniffer.debug.root-ca"
        #else
        "com.gloomikon.sniffer.root-ca"
        #endif
    }

    nonisolated static var certificateFile: URL {
        AppPaths.support.appendingPathComponent({
            #if DEBUG
            "root-ca-debug.pem"
            #else
            "root-ca.pem"
            #endif
        }())
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.policyKey),
           let saved = try? JSONDecoder().decode(DecodePolicy.self, from: data) {
            policy = saved
        } else {
            policy = DecodePolicy()
        }
    }

    func load() async {
        status = .loading
        let tag = Self.keychainTag
        let file = Self.certificateFile
        do {
            let authority = try await Task.detached(priority: .userInitiated) {
                try KeychainRootStore.loadOrCreate(tag: tag, certificateFile: file)
            }.value
            self.authority = authority
            status = .ready
            onAuthorityReady?(authority)
            await refresh()
        } catch {
            status = .failed(Self.describe(error))
            await refresh()   // simulators are still listed, so the UI doesn't claim none is running
        }
    }

    /// Keychain refusals surface from swift-certificates as "unsupported private key": say what to do instead.
    private static func describe(_ error: Error) -> String {
        let text = String(describing: error)
        if text.contains("unsupportedPrivateKey") || text.contains("SecKey") || error is KeychainRootStore.Failure {
            return "macOS didn't let Sniffer use its certificate key (the Keychain prompt was denied or closed). "
                + "Click Try Again and choose Always Allow."
        }
        return error.localizedDescription
    }

    /// Re-reads simulators and trust state (cheap enough to call when a certificate window appears).
    func refresh() async {
        // Without the certificate there is nothing to check trust for, but simulators are still listed.
        let sha = try? authority?.rootSHA256
        let der = try? authority?.rootDER
        refreshGeneration += 1
        let generation = refreshGeneration
        let found = await Task.detached {
            let devices = (try? SimulatorTrust.devices()) ?? []
            guard let sha, let der else { return (devices, Set<String>(), false) }
            let installed = Set(devices.filter { SimulatorTrust.isInstalled(rootSHA256: sha, on: $0) }.map(\.id))
            return (devices, installed, MacTrust.isTrusted(certificateDER: der))
        }.value
        guard generation == refreshGeneration else { return }
        simulators = found.0
        installedSimulators = found.1
        trustedOnMac = found.2
    }

    func install(on device: SimulatorTrust.Device) async {
        await install(on: device, refreshAfter: true)
    }

    private func install(on device: SimulatorTrust.Device, refreshAfter: Bool) async {
        guard let pem = try? authority?.rootPEM else { return }
        await perform(device.id, refreshAfter: refreshAfter) {
            try Self.withFreshPEM(pem) { try SimulatorTrust.install(rootPEMFile: $0, on: device) }
        }
    }

    /// Installs on every booted simulator that lacks the certificate; refreshes once at the end.
    /// `lastError` names every device that failed, not just the last one tried.
    func installOnAllBooted() async {
        var failures: [String] = []
        for device in simulators where device.isBooted && !installedSimulators.contains(device.id) {
            await install(on: device, refreshAfter: false)
            if let error = lastError { failures.append("\(device.name): \(error)") }
        }
        await refresh()
        lastError = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    func remove(from device: SimulatorTrust.Device) async {
        guard let sha = try? authority?.rootSHA256 else { return }
        await perform(device.id) {
            try SimulatorTrust.remove(rootSHA256: sha, from: device)
        }
    }

    /// Copies the certificate to an Android device; the person finishes the installation there.
    func sendCertificate(to device: AndroidDevices.Device) async throws {
        guard let pem = try authority?.rootPEM else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "The certificate isn't ready yet."])
        }
        try await Task.detached(priority: .userInitiated) {
            try Self.withFreshPEM(pem) { try AndroidDevices.sendCertificate($0, to: device) }
        }.value
    }

    func trustOnMac() async {
        guard let pem = try? authority?.rootPEM else { return }
        await perform("mac") {
            try Self.withFreshPEM(pem) { try MacTrust.trust(pemFile: $0) }
        }
    }

    func untrustOnMac() async {
        guard let sha1 = try? authority?.rootSHA1Hex, let pem = try? authority?.rootPEM else { return }
        await perform("mac") {
            try Self.withFreshPEM(pem) { try MacTrust.untrust(pemFile: $0, sha1Hex: sha1) }
        }
    }

    /// Writes the root certificate (public part only, PEM) to a file the user picked.
    func exportCertificate(to url: URL) throws {
        guard let pem = try authority?.rootPEM else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The certificate isn't ready yet."])
        }
        try Data(pem.utf8).write(to: url, options: .atomic)
    }

    func decode(host: String) {
        guard !policy.shouldDecode(host) else { return }
        policy.hosts.append(host.lowercased())
    }

    func stopDecoding(host: String) {
        policy.hosts.removeAll { $0.caseInsensitiveCompare(host) == .orderedSame }
    }

    /// Never decode `host` (added to the Exclude list), whatever app, wildcard or "all domains" setting decodes it.
    func exclude(host: String) {
        let host = host.lowercased()
        guard !policy.isExcluded(host) else { return }
        policy.excluded.append(host)
    }

    /// Decode every host this app talks to (except excluded ones). A simulator app is keyed by its bundle id,
    /// so this covers it on every simulator. Applies to new connections.
    func decode(app client: Client) {
        guard !isDecoding(app: client) else { return }
        policy.apps.append(client.decodeKey)
    }

    func stopDecoding(app client: Client) {
        let key = client.decodeKey
        guard policy.apps.contains(key) else { return }
        policy.apps.removeAll { $0 == key }
    }

    func isDecoding(app client: Client) -> Bool {
        policy.decodes(app: client)
    }

    /// Trust is installed from the certificate in memory, written to a private temp folder just for the call:
    /// the PEM in Application Support could have been swapped by another process.
    nonisolated private static func withFreshPEM(_ pem: String, _ work: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sniffer-ca-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Sniffer Root CA.pem")
        try Data(pem.utf8).write(to: file, options: .withoutOverwriting)
        try work(file)
    }

    private func perform(_ id: String, refreshAfter: Bool = true, _ work: @escaping @Sendable () throws -> Void) async {
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await Task.detached(priority: .userInitiated) { try work() }.value
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        if refreshAfter { await refresh() }
    }

    private func savePolicy() {
        if let data = try? JSONEncoder().encode(policy) {
            UserDefaults.standard.set(data, forKey: Self.policyKey)
        }
    }
}

/// Where the app keeps its files.
nonisolated enum AppPaths {
    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if DEBUG
        return base.appendingPathComponent("Sniffer Debug", isDirectory: true)
        #else
        return base.appendingPathComponent("Sniffer", isDirectory: true)
        #endif
    }

    static var rules: URL { support.appendingPathComponent("Rules", isDirectory: true) }
}
