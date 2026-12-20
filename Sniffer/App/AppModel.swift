import Foundation
import Observation
import SnifferCore

/// Everything the app runs, wired together once: capture, HTTPS decoding, rules, the system proxy.
@Observable
final class AppModel {
    let capture = CaptureController()
    let certificates = CertificateController()
    let rules = RulesController()
    let systemProxy = SystemProxyController()
    let settings = AppSettings()
    let mcp = MCPController()
    @ObservationIgnored private lazy var mcpBridge = MCPBridge(store: capture.store, rules: rules, settings: settings)

    private var started = false
    /// Set when the last port change failed (the old port is back in use).
    private(set) var portChangeError: String?

    init() {
        if let interceptor = rules.interceptor {
            capture.setInterception { $0.interceptor = interceptor }
        }
        certificates.onAuthorityReady = { [weak self] authority in
            self?.applyDecoding(authority: authority)
        }
        certificates.onPolicyChange = { [weak self] _ in
            guard let self, let authority = self.certificates.authority else { return }
            self.applyDecoding(authority: authority)
        }
    }

    /// True while the app only hosts unit tests: then it must not listen, touch the Keychain (each test build
    /// has a new signature, so macOS would ask for the login password) or change the system proxy.
    static let isTestHost: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil || NSClassFromString("XCTestCase") != nil
    }()

    /// Runs once at launch.
    func start() async {
        guard !started, !Self.isTestHost else { return }
        started = true
        await capture.start(port: settings.port)
        applyMCP()
        // The certificate load can wait on a macOS Keychain prompt (after each rebuild): don't block the rest on it.
        async let certificate: Void = certificates.load()
        await systemProxy.refresh()
        await overrideSystemProxyIfOptedIn()
        await certificate
    }

    /// "Override macOS Proxy when Sniffer starts" (turned on by finishing onboarding): point the Mac at Sniffer once
    /// the listener is up. Never installs the helper by itself; quitting restores the previous settings.
    private func overrideSystemProxyIfOptedIn() async {
        guard settings.autoOverrideSystemProxy, let port = capture.port else { return }
        switch systemProxy.state {
        case .off:
            await systemProxy.enable(port: port)
        case .on(let current) where current != port:
            await systemProxy.enable(port: port)
        default:
            break
        }
    }

    /// Starts or stops the control socket to match the setting.
    func applyMCP() {
        mcp.apply(enabled: settings.mcpEnabled, bridge: mcpBridge)
    }

    /// Restarts the listener on a new port; the system proxy follows if it was on.
    func changePort(to port: Int) async {
        portChangeError = nil
        guard port != capture.port else { return }
        let wasOn = systemProxy.isOn
        if wasOn { await systemProxy.disable() }
        let oldPort = capture.port ?? settings.port
        await capture.stop()
        await capture.start(port: port)
        if capture.isListening {
            settings.port = port
        } else {
            // Busy or refused: go back to the port that worked, keep the saved setting.
            let failure = capture.status
            await capture.stop()
            await capture.start(port: oldPort)
            portChangeError = if case .failed(let message) = failure { message } else { "Port \(port) is not available." }
        }
        if wasOn, let listening = capture.port { await systemProxy.enable(port: listening) }
    }

    /// Flips the system proxy. Ignored while a flip is still being applied, so two quick clicks can't race.
    func toggleSystemProxy() async {
        guard systemProxy.pendingOn == nil else { return }
        if systemProxy.isOn {
            await systemProxy.disable()
        } else if let port = capture.port {
            await systemProxy.enable(port: port)
        }
    }

    /// Called from applicationShouldTerminate: put the Mac's proxy settings back before quitting.
    func prepareForQuit() async {
        await systemProxy.disableForQuit()
        mcp.stop()
        await capture.stop()
    }

    private func applyDecoding(authority: CertificateAuthority) {
        let policy = certificates.policy
        capture.setInterception {
            $0.authority = authority
            // Hosts, client apps and exclusions; a CONNECT waits briefly for its client only when apps are listed.
            $0.apply(policy)
        }
    }
}

/// Small persisted preferences.
@Observable
final class AppSettings {
    private let defaults = UserDefaults.standard

    var port: Int {
        didSet { defaults.set(port, forKey: "port") }
    }

    /// The local MCP server answers coding agents only when this is on.
    var mcpEnabled: Bool {
        didSet { defaults.set(mcpEnabled, forKey: "mcpEnabled") }
    }

    /// Off: secrets in headers, cookies, JSON fields and URLs are masked before an agent sees them.
    /// Never saved: each launch starts masked, so nothing outside the app (e.g. `defaults write`) can turn it on.
    var mcpRevealSecrets = false

    /// On: IP-named fields and public IPv4 addresses are masked too. Never saved, like `mcpRevealSecrets`.
    var mcpMaskIPAddresses = true

    /// On: long random-looking URL path segments (signed CDN links) are masked too. Never saved.
    var mcpMaskPathTokens = true

    /// Name of the trial Dock icon (`DockIcon.choices`); empty = bundled AppIcon.
    var dockIcon: String {
        didSet { defaults.set(dockIcon, forKey: "dockIcon") }
    }

    /// Off: rules an agent creates or edits stay disabled until the owner turns them on.
    var agentMayEnableRules: Bool {
        didSet { defaults.set(agentMayEnableRules, forKey: "agentMayEnableRules") }
    }

    /// On: Sniffer turns the system proxy on at launch (when the helper is installed). Set by finishing onboarding.
    var autoOverrideSystemProxy: Bool {
        didSet { defaults.set(autoOverrideSystemProxy, forKey: "autoOverrideSystemProxy") }
    }

    init() {
        autoOverrideSystemProxy = defaults.bool(forKey: "autoOverrideSystemProxy")
        let saved = defaults.integer(forKey: "port")
        port = (1024...65535).contains(saved) ? saved : ProxyServer.defaultPort
        mcpEnabled = defaults.bool(forKey: "mcpEnabled")
        defaults.removeObject(forKey: "mcpRevealSecrets")
        agentMayEnableRules = defaults.bool(forKey: "agentMayEnableRules")
        let icon = defaults.string(forKey: "dockIcon") ?? ""
        dockIcon = DockIcon.choices.contains(icon) ? icon : ""
    }
}
