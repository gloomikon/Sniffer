import Foundation
import SystemConfiguration

/// SystemConfiguration failures. The SCError code is captured when the error is thrown, not when it is printed.
enum SystemConfigurationError: Error, LocalizedError {
    case preferencesUnavailable(Int32)
    case lockFailed(Int32)
    case commitFailed(Int32)
    case applyFailed(Int32)
    case serviceUpdateFailed(String, Int32)

    var errorDescription: String? {
        func text(_ code: Int32) -> String { "\(String(cString: SCErrorString(code))) (\(code))" }
        switch self {
        case .preferencesUnavailable(let code): return "Cannot open network preferences: \(text(code))"
        case .lockFailed(let code): return "Network preferences are busy: \(text(code))"
        case .commitFailed(let code): return "Cannot save network preferences: \(text(code))"
        case .applyFailed(let code): return "Cannot apply network preferences: \(text(code))"
        case .serviceUpdateFailed(let name, let code): return "Cannot update proxy settings of \(name): \(text(code))"
        }
    }
}

/// Proxy settings through SCPreferences (the same store System Settings and networksetup use).
/// Only the keys in `ServiceProxySettings` are written; every other key of a service stays as it is.
final class SystemConfigurationBackend: ProxySettingsBackend {
    private let name = "com.gloomikon.sniffer.helper" as CFString

    func services() throws -> [NetworkServiceProxies] {
        guard let prefs = SCPreferencesCreate(nil, name, nil) else { throw SystemConfigurationError.preferencesUnavailable(SCError()) }
        return allServices(prefs).compactMap { service in
            guard let id = SCNetworkServiceGetServiceID(service) as String? else { return nil }
            let configuration = proxyConfiguration(of: service)
            return NetworkServiceProxies(
                id: id,
                name: (SCNetworkServiceGetName(service) as String?) ?? id,
                enabled: SCNetworkServiceGetEnabled(service),
                settings: ServiceProxySettings(dictionary: configuration),
                autoProxyEnabled: NetworkServiceProxies.autoProxyEnabled(in: configuration)
            )
        }
    }

    func apply(_ changes: [String: ServiceProxySettings]) throws {
        guard !changes.isEmpty else { return }
        guard let prefs = SCPreferencesCreate(nil, name, nil) else { throw SystemConfigurationError.preferencesUnavailable(SCError()) }
        try lock(prefs)
        defer { SCPreferencesUnlock(prefs) }

        for service in allServices(prefs) {
            guard let id = SCNetworkServiceGetServiceID(service) as String?, let settings = changes[id] else { continue }
            let serviceName = (SCNetworkServiceGetName(service) as String?) ?? id
            var proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
            if proxies == nil {
                guard SCNetworkServiceAddProtocolType(service, kSCNetworkProtocolTypeProxies) else {
                    throw SystemConfigurationError.serviceUpdateFailed(serviceName, SCError())
                }
                proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
            }
            guard let proxies else { throw SystemConfigurationError.serviceUpdateFailed(serviceName, SCError()) }
            let current = (SCNetworkProtocolGetConfiguration(proxies) as? [String: Any]) ?? [:]
            let updated = settings.merged(into: current)
            guard SCNetworkProtocolSetConfiguration(proxies, updated as CFDictionary) else {
                throw SystemConfigurationError.serviceUpdateFailed(serviceName, SCError())
            }
        }
        guard SCPreferencesCommitChanges(prefs) else { throw SystemConfigurationError.commitFailed(SCError()) }
        guard SCPreferencesApplyChanges(prefs) else { throw SystemConfigurationError.applyFailed(SCError()) }
    }

    /// Never waits forever on another writer (System Settings, networksetup): a few short tries, then an error.
    private func lock(_ prefs: SCPreferences) throws {
        for attempt in 0..<10 {
            if SCPreferencesLock(prefs, false) { return }
            let code = SCError()
            if attempt == 9 { throw SystemConfigurationError.lockFailed(code) }
            usleep(200_000)
        }
    }

    private func allServices(_ prefs: SCPreferences) -> [SCNetworkService] {
        (SCNetworkServiceCopyAll(prefs) as? [SCNetworkService]) ?? []
    }

    private func proxyConfiguration(of service: SCNetworkService) -> [String: Any] {
        guard let proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { return [:] }
        return (SCNetworkProtocolGetConfiguration(proxies) as? [String: Any]) ?? [:]
    }
}
