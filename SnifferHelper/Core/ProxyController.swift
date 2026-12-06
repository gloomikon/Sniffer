import Foundation

nonisolated enum ProxyControllerError: Error, Equatable, LocalizedError {
    case invalidPort(Int)
    case noEnabledServices

    var errorDescription: String? {
        switch self {
        case .invalidPort(let port): "Port \(port) is outside \(PortValidation.allowed.lowerBound)…\(PortValidation.allowed.upperBound)."
        case .noEnabledServices: "No enabled network service to configure."
        }
    }
}

/// Pure enable/restore logic. Not thread-safe: the helper calls it from one serial queue.
nonisolated final class ProxyController {
    private let backend: ProxySettingsBackend
    private let store: SavedStateStore
    private let host: String
    /// Port of the last successful enable in this process. Used when the saved file is unreadable.
    private(set) var lastKnownPort: Int?

    init(backend: ProxySettingsBackend, store: SavedStateStore, host: String = "127.0.0.1") {
        self.backend = backend
        self.store = store
        self.host = host
    }

    /// Port the proxy is enabled on, or nil when nothing (readable) is saved.
    func enabledPort() throws -> Int? {
        (try? store.load())?.port
    }

    /// True when an enabled service has a PAC file or auto-discovery on (it can override the web proxy).
    func autoProxyEnabled() throws -> Bool {
        try backend.services().contains { $0.enabled && $0.autoProxyEnabled }
    }

    /// Saves the previous settings (once per enable/restore cycle), then points every enabled service at `host:port`.
    /// Calling it again while enabled re-applies (covers services that appeared since) and keeps the first snapshot.
    func enable(port: Int) throws {
        guard PortValidation.isValid(port) else { throw ProxyControllerError.invalidPort(port) }
        // An unreadable snapshot is cleaned up first, then a fresh one is taken below.
        let saved = try loadOrRecover()
        let enabled = try backend.services().filter(\.enabled)
        guard !enabled.isEmpty else { throw ProxyControllerError.noEnabledServices }

        var state = saved ?? SavedProxyState(port: port, services: [:])
        let oldPort = state.port
        for service in enabled where state.services[service.id] == nil {
            state.services[service.id] = snapshot(of: service.settings, ports: [oldPort, port])
        }
        state.port = port
        // Persist before touching anything, so a crash in between can always be undone.
        try store.save(state)

        var changes: [String: ServiceProxySettings] = [:]
        for service in enabled {
            changes[service.id] = service.settings.proxied(host: host, port: port)
        }
        try backend.apply(changes)
        lastKnownPort = port
    }

    /// Restores the saved settings and deletes the saved file. Returns false when there was nothing to restore.
    /// Services that are not in the snapshot (added after enabling) are only touched if they point at our port:
    /// then their web proxies are turned off. An unreadable saved file is moved aside and a best-effort cleanup runs.
    @discardableResult
    func restore() throws -> Bool {
        let state: SavedProxyState
        do {
            guard let loaded = try store.load() else { return false }
            state = loaded
        } catch {
            try recoverFromUnreadableSnapshot()
            return true
        }
        var changes: [String: ServiceProxySettings] = [:]
        for service in try backend.services() {
            if let saved = state.services[service.id] {
                if saved != service.settings { changes[service.id] = saved }
            } else if service.settings.pointsAt(host: host, port: state.port) {
                changes[service.id] = service.settings.proxiesOff()
            }
        }
        if !changes.isEmpty { try backend.apply(changes) }
        try store.delete()
        lastKnownPort = nil
        return true
    }

    private func loadOrRecover() throws -> SavedProxyState? {
        do {
            return try store.load()
        } catch {
            try recoverFromUnreadableSnapshot()
            return nil
        }
    }

    /// The previous settings are lost. Move the file aside and turn off web proxies that point at us: at our
    /// last-known port if this process enabled it, otherwise at 127.0.0.1 with any port 1024–65535 (a dead
    /// local proxy breaks the network; a missing one does not).
    private func recoverFromUnreadableSnapshot() throws {
        try store.quarantine()
        let ports = lastKnownPort.map { $0...$0 } ?? PortValidation.allowed
        var changes: [String: ServiceProxySettings] = [:]
        for service in try backend.services() where service.settings.pointsAt(host: host, ports: ports) {
            changes[service.id] = service.settings.proxiesOff()
        }
        if !changes.isEmpty { try backend.apply(changes) }
        lastKnownPort = nil
    }

    /// A service already pointing at our own port (left over from a lost snapshot) is saved with proxies off,
    /// so restoring never leaves it pointing at a dead port.
    private func snapshot(of settings: ServiceProxySettings, ports: [Int]) -> ServiceProxySettings {
        var result = settings
        if ports.contains(where: { (result.httpEnable ?? 0) != 0 && result.httpProxy == host && result.httpPort == $0 }) {
            result.httpEnable = 0
        }
        if ports.contains(where: { (result.httpsEnable ?? 0) != 0 && result.httpsProxy == host && result.httpsPort == $0 }) {
            result.httpsEnable = 0
        }
        return result
    }
}
