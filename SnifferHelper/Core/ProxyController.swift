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

    init(backend: ProxySettingsBackend, store: SavedStateStore, host: String = "127.0.0.1") {
        self.backend = backend
        self.store = store
        self.host = host
    }

    /// Port the proxy is enabled on, or nil when nothing is saved (proxy not ours).
    func enabledPort() throws -> Int? {
        try store.load()?.port
    }

    /// Saves the previous settings (once per enable/restore cycle), then points every enabled service at `host:port`.
    /// Calling it again while enabled re-applies (covers services that appeared since) and keeps the first snapshot.
    func enable(port: Int) throws {
        guard PortValidation.isValid(port) else { throw ProxyControllerError.invalidPort(port) }
        let enabled = try backend.services().filter(\.enabled)
        guard !enabled.isEmpty else { throw ProxyControllerError.noEnabledServices }

        var state = try store.load() ?? SavedProxyState(port: port, services: [:])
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
    }

    /// Restores the saved settings and deletes the saved file. Returns false when there was nothing to restore.
    /// Services that are not in the snapshot (added after enabling) are only touched if they point at our port:
    /// then their web proxies are turned off.
    @discardableResult
    func restore() throws -> Bool {
        guard let state = try store.load() else { return false }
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
        return true
    }

    /// A service already pointing at our own port (left over from a lost snapshot) is saved with proxies off,
    /// so restoring never leaves it pointing at a dead port.
    private func snapshot(of settings: ServiceProxySettings, ports: [Int]) -> ServiceProxySettings {
        var result = settings
        if ports.contains(where: { result.httpEnable ?? 0 != 0 && result.httpProxy == host && result.httpPort == $0 }) {
            result.httpEnable = 0
        }
        if ports.contains(where: { result.httpsEnable ?? 0 != 0 && result.httpsProxy == host && result.httpsPort == $0 }) {
            result.httpsEnable = 0
        }
        return result
    }
}
