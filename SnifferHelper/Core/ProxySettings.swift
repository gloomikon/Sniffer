import Foundation

/// The proxy keys the helper touches on one network service. Every value is optional so that a key that was
/// absent before is removed again on restore. All other keys of the service's proxy dictionary are left alone.
nonisolated struct ServiceProxySettings: Codable, Equatable, Sendable {
    var httpEnable: Int?
    var httpProxy: String?
    var httpPort: Int?
    var httpsEnable: Int?
    var httpsProxy: String?
    var httpsPort: Int?
    /// Bypass domains (`ExceptionsList`).
    var exceptionsList: [String]?

    /// Keys as used by SystemConfiguration (`kSCPropNetProxies…`).
    enum Key {
        static let httpEnable = "HTTPEnable"
        static let httpProxy = "HTTPProxy"
        static let httpPort = "HTTPPort"
        static let httpsEnable = "HTTPSEnable"
        static let httpsProxy = "HTTPSProxy"
        static let httpsPort = "HTTPSPort"
        static let exceptionsList = "ExceptionsList"
    }

    init(
        httpEnable: Int? = nil, httpProxy: String? = nil, httpPort: Int? = nil,
        httpsEnable: Int? = nil, httpsProxy: String? = nil, httpsPort: Int? = nil,
        exceptionsList: [String]? = nil
    ) {
        self.httpEnable = httpEnable
        self.httpProxy = httpProxy
        self.httpPort = httpPort
        self.httpsEnable = httpsEnable
        self.httpsProxy = httpsProxy
        self.httpsPort = httpsPort
        self.exceptionsList = exceptionsList
    }

    init(dictionary: [String: Any]) {
        func int(_ key: String) -> Int? { (dictionary[key] as? NSNumber)?.intValue }
        httpEnable = int(Key.httpEnable)
        httpProxy = dictionary[Key.httpProxy] as? String
        httpPort = int(Key.httpPort)
        httpsEnable = int(Key.httpsEnable)
        httpsProxy = dictionary[Key.httpsProxy] as? String
        httpsPort = int(Key.httpsPort)
        exceptionsList = dictionary[Key.exceptionsList] as? [String]
    }

    /// Writes these values into an existing proxy dictionary: nil removes the key, other keys stay as they are.
    func merged(into dictionary: [String: Any]) -> [String: Any] {
        var result = dictionary
        result[Key.httpEnable] = httpEnable.map { NSNumber(value: $0) }
        result[Key.httpProxy] = httpProxy
        result[Key.httpPort] = httpPort.map { NSNumber(value: $0) }
        result[Key.httpsEnable] = httpsEnable.map { NSNumber(value: $0) }
        result[Key.httpsProxy] = httpsProxy
        result[Key.httpsPort] = httpsPort.map { NSNumber(value: $0) }
        result[Key.exceptionsList] = exceptionsList
        return result
    }

    /// True when the web or secure web proxy is on and points at `host` with a port in `ports`.
    func pointsAt(host: String, ports: ClosedRange<Int>) -> Bool {
        let http = (httpEnable ?? 0) != 0 && httpProxy == host && httpPort.map(ports.contains) == true
        let https = (httpsEnable ?? 0) != 0 && httpsProxy == host && httpsPort.map(ports.contains) == true
        return http || https
    }

    /// True when the web or secure web proxy is on and points at `host:port`.
    func pointsAt(host: String, port: Int) -> Bool {
        let http = (httpEnable ?? 0) != 0 && httpProxy == host && httpPort == port
        let https = (httpsEnable ?? 0) != 0 && httpsProxy == host && httpsPort == port
        return http || https
    }

    /// Web + secure web proxy on `host:port`; bypass list unchanged.
    func proxied(host: String, port: Int) -> ServiceProxySettings {
        var copy = self
        copy.httpEnable = 1
        copy.httpProxy = host
        copy.httpPort = port
        copy.httpsEnable = 1
        copy.httpsProxy = host
        copy.httpsPort = port
        return copy
    }

    /// Web + secure web proxy off; host, port and bypass list unchanged.
    func proxiesOff() -> ServiceProxySettings {
        var copy = self
        copy.httpEnable = 0
        copy.httpsEnable = 0
        return copy
    }
}

/// One network service as seen by the backend.
nonisolated struct NetworkServiceProxies: Equatable, Sendable {
    var id: String
    var name: String
    var enabled: Bool
    var settings: ServiceProxySettings
    /// Read-only: a PAC file (`ProxyAutoConfigEnable`) or auto-discovery (`ProxyAutoDiscoveryEnable`) is on.
    /// macOS prefers it over the web proxy, so it can route traffic around Sniffer. The helper never changes it.
    var autoProxyEnabled: Bool = false

    static func autoProxyEnabled(in dictionary: [String: Any]) -> Bool {
        let pac = (dictionary["ProxyAutoConfigEnable"] as? NSNumber)?.intValue ?? 0
        let discovery = (dictionary["ProxyAutoDiscoveryEnable"] as? NSNumber)?.intValue ?? 0
        return pac != 0 || discovery != 0
    }
}

/// Reads and writes proxy settings. The real implementation uses SCPreferences; tests use a fake.
nonisolated protocol ProxySettingsBackend: AnyObject {
    func services() throws -> [NetworkServiceProxies]
    /// Writes the given settings (by service id) in one commit. Services not in `changes` are untouched.
    func apply(_ changes: [String: ServiceProxySettings]) throws
}

/// What the helper saves before its first change: the previous settings of every enabled service.
nonisolated struct SavedProxyState: Codable, Equatable, Sendable {
    var formatVersion: Int = 1
    /// The port the helper pointed the services at.
    var port: Int
    var services: [String: ServiceProxySettings]
}

nonisolated enum PortValidation {
    static let allowed = 1024...65535

    static func isValid(_ port: Int) -> Bool { allowed.contains(port) }
}
