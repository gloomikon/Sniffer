import Foundation
import SystemConfiguration

enum SystemConfigurationError: Error, LocalizedError {
    case preferencesUnavailable
    case lockFailed
    case commitFailed
    case applyFailed
    case serviceUpdateFailed(String)

    var errorDescription: String? {
        let detail = String(cString: SCErrorString(SCError()))
        switch self {
        case .preferencesUnavailable: return "Cannot open network preferences: \(detail)"
        case .lockFailed: return "Cannot lock network preferences: \(detail)"
        case .commitFailed: return "Cannot save network preferences: \(detail)"
        case .applyFailed: return "Cannot apply network preferences: \(detail)"
        case .serviceUpdateFailed(let name): return "Cannot update proxy settings of \(name): \(detail)"
        }
    }
}

/// Proxy settings through SCPreferences (the same store System Settings and networksetup use).
/// Only the keys in `ServiceProxySettings` are written; every other key of a service stays as it is.
final class SystemConfigurationBackend: ProxySettingsBackend {
    private let name = "com.gloomikon.sniffer.helper" as CFString

    func services() throws -> [NetworkServiceProxies] {
        guard let prefs = SCPreferencesCreate(nil, name, nil) else { throw SystemConfigurationError.preferencesUnavailable }
        return allServices(prefs).compactMap { service in
            guard let id = SCNetworkServiceGetServiceID(service) as String? else { return nil }
            return NetworkServiceProxies(
                id: id,
                name: (SCNetworkServiceGetName(service) as String?) ?? id,
                enabled: SCNetworkServiceGetEnabled(service),
                settings: ServiceProxySettings(dictionary: proxyConfiguration(of: service))
            )
        }
    }

    func apply(_ changes: [String: ServiceProxySettings]) throws {
        guard !changes.isEmpty else { return }
        guard let prefs = SCPreferencesCreate(nil, name, nil) else { throw SystemConfigurationError.preferencesUnavailable }
        guard SCPreferencesLock(prefs, true) else { throw SystemConfigurationError.lockFailed }
        defer { SCPreferencesUnlock(prefs) }

        for service in allServices(prefs) {
            guard let id = SCNetworkServiceGetServiceID(service) as String?, let settings = changes[id] else { continue }
            let serviceName = (SCNetworkServiceGetName(service) as String?) ?? id
            var proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
            if proxies == nil {
                guard SCNetworkServiceAddProtocolType(service, kSCNetworkProtocolTypeProxies) else {
                    throw SystemConfigurationError.serviceUpdateFailed(serviceName)
                }
                proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
            }
            guard let proxies else { throw SystemConfigurationError.serviceUpdateFailed(serviceName) }
            let current = (SCNetworkProtocolGetConfiguration(proxies) as? [String: Any]) ?? [:]
            let updated = settings.merged(into: current)
            guard SCNetworkProtocolSetConfiguration(proxies, updated as CFDictionary) else {
                throw SystemConfigurationError.serviceUpdateFailed(serviceName)
            }
        }
        guard SCPreferencesCommitChanges(prefs) else { throw SystemConfigurationError.commitFailed }
        guard SCPreferencesApplyChanges(prefs) else { throw SystemConfigurationError.applyFailed }
    }

    private func allServices(_ prefs: SCPreferences) -> [SCNetworkService] {
        (SCNetworkServiceCopyAll(prefs) as? [SCNetworkService]) ?? []
    }

    private func proxyConfiguration(of service: SCNetworkService) -> [String: Any] {
        guard let proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { return [:] }
        return (SCNetworkProtocolGetConfiguration(proxies) as? [String: Any]) ?? [:]
    }
}
