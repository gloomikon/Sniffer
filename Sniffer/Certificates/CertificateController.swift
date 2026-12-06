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
    static var keychainTag: String {
        #if DEBUG
        "com.gloomikon.sniffer.debug.root-ca"
        #else
        "com.gloomikon.sniffer.root-ca"
        #endif
    }

    static var certificateFile: URL {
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
            status = .failed(error.localizedDescription)
        }
    }

    /// Re-reads simulators and trust state (cheap enough to call when the Setup screen appears).
    func refresh() async {
        guard let authority, let sha = try? authority.rootSHA256, let der = try? authority.rootDER else { return }
        let found = await Task.detached {
            let devices = (try? SimulatorTrust.devices(rootSHA256: sha)) ?? []
            let installed = Set(devices.filter { SimulatorTrust.isInstalled(rootSHA256: sha, on: $0) }.map(\.id))
            return (devices, installed, MacTrust.isTrusted(certificateDER: der))
        }.value
        simulators = found.0
        installedSimulators = found.1
        trustedOnMac = found.2
    }

    func install(on device: SimulatorTrust.Device) async {
        await perform(device.id) {
            try SimulatorTrust.install(rootPEMFile: Self.certificateFile, on: device)
        }
    }

    func installOnAllBooted() async {
        for device in simulators where device.isBooted && !installedSimulators.contains(device.id) {
            await install(on: device)
        }
    }

    func remove(from device: SimulatorTrust.Device) async {
        guard let sha = try? authority?.rootSHA256 else { return }
        await perform(device.id) {
            try SimulatorTrust.remove(rootSHA256: sha, from: device)
        }
    }

    func trustOnMac() async {
        await perform("mac") {
            try MacTrust.trust(pemFile: Self.certificateFile)
        }
    }

    func untrustOnMac() async {
        guard let sha1 = try? authority?.rootSHA1Hex else { return }
        await perform("mac") {
            try MacTrust.untrust(pemFile: Self.certificateFile, sha1Hex: sha1)
        }
    }

    func decode(host: String) {
        guard !policy.shouldDecode(host) else { return }
        policy.hosts.append(host.lowercased())
    }

    func stopDecoding(host: String) {
        policy.hosts.removeAll { $0.caseInsensitiveCompare(host) == .orderedSame }
    }

    private func perform(_ id: String, _ work: @escaping @Sendable () throws -> Void) async {
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await Task.detached(priority: .userInitiated) { try work() }.value
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        await refresh()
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
