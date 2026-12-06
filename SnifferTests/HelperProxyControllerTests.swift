import Darwin
import Foundation
import Testing

// The helper's pure logic (SnifferHelper/Core) is compiled into this test target; nothing here touches the
// real network settings: every test uses an in-memory backend.

private final class FakeBackend: ProxySettingsBackend {
    var items: [NetworkServiceProxies]
    var applyCount = 0
    var failNextApply = false

    init(_ items: [NetworkServiceProxies]) {
        self.items = items
    }

    func services() throws -> [NetworkServiceProxies] { items }

    func apply(_ changes: [String: ServiceProxySettings]) throws {
        if failNextApply {
            failNextApply = false
            throw CocoaError(.fileWriteUnknown)
        }
        applyCount += 1
        for index in items.indices {
            if let settings = changes[items[index].id] { items[index].settings = settings }
        }
    }

    func settings(_ id: String) -> ServiceProxySettings? {
        items.first { $0.id == id }?.settings
    }
}

private final class MemoryStore: SavedStateStore {
    var state: SavedProxyState?
    var corrupt = false
    var quarantined = false
    func load() throws -> SavedProxyState? {
        if corrupt { throw CocoaError(.propertyListReadCorrupt) }
        return state
    }
    func save(_ state: SavedProxyState) throws {
        self.state = state
        corrupt = false
    }
    func delete() throws { state = nil }
    func quarantine() throws {
        quarantined = true
        corrupt = false
        state = nil
    }
}

private let wifiOriginal = ServiceProxySettings(
    httpEnable: 1, httpProxy: "corp.proxy", httpPort: 3128,
    httpsEnable: 0, httpsProxy: nil, httpsPort: nil,
    exceptionsList: ["*.local", "169.254/16", "intranet.example"]
)

private func makeBackend() -> FakeBackend {
    FakeBackend([
        NetworkServiceProxies(id: "wifi", name: "Wi-Fi", enabled: true, settings: wifiOriginal),
        NetworkServiceProxies(id: "eth", name: "Ethernet", enabled: true, settings: ServiceProxySettings()),
        NetworkServiceProxies(id: "vpn", name: "VPN", enabled: false, settings: ServiceProxySettings(httpEnable: 0)),
    ])
}

struct HelperProxyControllerTests {
    @Test func enablePointsEnabledServicesAtLoopbackAndKeepsBypassList() throws {
        let backend = makeBackend()
        let store = MemoryStore()
        let controller = ProxyController(backend: backend, store: store)

        try controller.enable(port: 9190)

        let wifi = try #require(backend.settings("wifi"))
        #expect(wifi.httpEnable == 1 && wifi.httpProxy == "127.0.0.1" && wifi.httpPort == 9190)
        #expect(wifi.httpsEnable == 1 && wifi.httpsProxy == "127.0.0.1" && wifi.httpsPort == 9190)
        #expect(wifi.exceptionsList == wifiOriginal.exceptionsList)
        #expect(backend.settings("eth")?.pointsAt(host: "127.0.0.1", port: 9190) == true)
        // Disabled services are left alone and not saved.
        #expect(backend.settings("vpn") == ServiceProxySettings(httpEnable: 0))
        #expect(store.state?.services.keys.sorted() == ["eth", "wifi"])
        #expect(try controller.enabledPort() == 9190)
    }

    @Test func restorePutsBackExactPreviousSettingsAndDeletesSavedFile() throws {
        let backend = makeBackend()
        let before = backend.items
        let store = MemoryStore()
        let controller = ProxyController(backend: backend, store: store)

        try controller.enable(port: 9190)
        #expect(try controller.restore())

        #expect(backend.items == before)
        #expect(store.state == nil)
        #expect(try controller.enabledPort() == nil)
        #expect(try controller.restore() == false)
    }

    @Test func secondEnableKeepsFirstSnapshot() throws {
        let backend = makeBackend()
        let before = backend.items
        let controller = ProxyController(backend: backend, store: MemoryStore())

        try controller.enable(port: 9190)
        try controller.enable(port: 9191)
        #expect(backend.settings("wifi")?.httpPort == 9191)
        try controller.restore()
        #expect(backend.items == before)
    }

    @Test func serviceAddedAfterEnable() throws {
        let backend = makeBackend()
        let controller = ProxyController(backend: backend, store: MemoryStore())
        try controller.enable(port: 9190)

        // A new service that points at us (e.g. copied settings) is switched off on restore…
        let pointing = ServiceProxySettings(
            httpEnable: 1, httpProxy: "127.0.0.1", httpPort: 9190,
            httpsEnable: 1, httpsProxy: "127.0.0.1", httpsPort: 9190, exceptionsList: ["*.local"]
        )
        backend.items.append(NetworkServiceProxies(id: "usb", name: "USB LAN", enabled: true, settings: pointing))
        // …and one with its own proxy is left untouched.
        let foreign = ServiceProxySettings(httpEnable: 1, httpProxy: "10.0.0.1", httpPort: 8080)
        backend.items.append(NetworkServiceProxies(id: "tb", name: "Thunderbolt", enabled: true, settings: foreign))

        try controller.restore()

        let usb = try #require(backend.settings("usb"))
        #expect(usb.httpEnable == 0 && usb.httpsEnable == 0)
        #expect(usb.exceptionsList == ["*.local"])
        #expect(backend.settings("tb") == foreign)
        #expect(backend.settings("wifi") == wifiOriginal)
    }

    @Test func reEnableCoversServiceAddedLater() throws {
        let backend = makeBackend()
        let controller = ProxyController(backend: backend, store: MemoryStore())
        try controller.enable(port: 9190)
        let original = ServiceProxySettings(httpEnable: 0, exceptionsList: ["a.test"])
        backend.items.append(NetworkServiceProxies(id: "usb", name: "USB LAN", enabled: true, settings: original))

        try controller.enable(port: 9190)
        #expect(backend.settings("usb")?.pointsAt(host: "127.0.0.1", port: 9190) == true)
        try controller.restore()
        #expect(backend.settings("usb") == original)
    }

    @Test func staleOwnProxyIsSavedAsOff() throws {
        // A lost snapshot left Wi-Fi pointing at our port: restoring must not keep it pointing at a dead port.
        let stale = ServiceProxySettings(
            httpEnable: 1, httpProxy: "127.0.0.1", httpPort: 9190,
            httpsEnable: 1, httpsProxy: "127.0.0.1", httpsPort: 9190
        )
        let backend = FakeBackend([NetworkServiceProxies(id: "wifi", name: "Wi-Fi", enabled: true, settings: stale)])
        let controller = ProxyController(backend: backend, store: MemoryStore())
        try controller.enable(port: 9190)
        try controller.restore()
        let wifi = try #require(backend.settings("wifi"))
        #expect(wifi.httpEnable == 0 && wifi.httpsEnable == 0)
    }

    @Test func savesBeforeChangingAndKeepsSnapshotWhenApplyFails() throws {
        let backend = makeBackend()
        backend.failNextApply = true
        let store = MemoryStore()
        let controller = ProxyController(backend: backend, store: store)
        #expect(throws: (any Error).self) { try controller.enable(port: 9190) }
        #expect(store.state != nil)
        #expect(backend.applyCount == 0)
    }

    @Test(arguments: [0, 80, 1023, 65536, -1, 100_000])
    func rejectsInvalidPorts(port: Int) throws {
        let backend = makeBackend()
        let store = MemoryStore()
        let controller = ProxyController(backend: backend, store: store)
        #expect(throws: ProxyControllerError.invalidPort(port)) { try controller.enable(port: port) }
        #expect(store.state == nil)
        #expect(backend.applyCount == 0)
    }

    @Test func portValidationBounds() {
        #expect(PortValidation.isValid(1024))
        #expect(PortValidation.isValid(9190))
        #expect(PortValidation.isValid(65535))
        #expect(!PortValidation.isValid(1023))
        #expect(!PortValidation.isValid(65536))
    }

    @Test func refusesWithoutEnabledServices() {
        let backend = FakeBackend([NetworkServiceProxies(id: "x", name: "X", enabled: false, settings: .init())])
        let controller = ProxyController(backend: backend, store: MemoryStore())
        #expect(throws: ProxyControllerError.noEnabledServices) { try controller.enable(port: 9190) }
    }
}

struct HelperCorruptSnapshotTests {
    private func loopback(_ port: Int) -> ServiceProxySettings {
        ServiceProxySettings(
            httpEnable: 1, httpProxy: "127.0.0.1", httpPort: port,
            httpsEnable: 1, httpsProxy: "127.0.0.1", httpsPort: port, exceptionsList: ["*.local"]
        )
    }

    @Test func unreadableSnapshotIsQuarantinedAndLoopbackProxiesTurnedOff() throws {
        let foreign = ServiceProxySettings(httpEnable: 1, httpProxy: "10.0.0.1", httpPort: 8080)
        let backend = FakeBackend([
            NetworkServiceProxies(id: "wifi", name: "Wi-Fi", enabled: true, settings: loopback(9190)),
            NetworkServiceProxies(id: "eth", name: "Ethernet", enabled: true, settings: foreign),
        ])
        let store = MemoryStore()
        store.corrupt = true
        let controller = ProxyController(backend: backend, store: store)

        #expect(try controller.restore())
        #expect(store.quarantined)
        let wifi = try #require(backend.settings("wifi"))
        #expect(wifi.httpEnable == 0 && wifi.httpsEnable == 0 && wifi.exceptionsList == ["*.local"])
        #expect(backend.settings("eth") == foreign)
        #expect(try controller.restore() == false) // no longer blocks
    }

    @Test func lastKnownPortLimitsCleanupToOurPort() throws {
        let backend = FakeBackend([
            NetworkServiceProxies(id: "wifi", name: "Wi-Fi", enabled: true, settings: ServiceProxySettings()),
        ])
        let store = MemoryStore()
        let controller = ProxyController(backend: backend, store: store)
        try controller.enable(port: 9190)
        // Another local proxy on a service added later, then the snapshot gets corrupted.
        backend.items.append(NetworkServiceProxies(id: "usb", name: "USB", enabled: true, settings: loopback(9090)))
        store.corrupt = true

        try controller.restore()
        #expect(backend.settings("wifi")?.httpEnable == 0)
        #expect(backend.settings("usb") == loopback(9090))
    }

    @Test func enableRecoversFromUnreadableSnapshot() throws {
        let backend = makeBackend()
        let store = MemoryStore()
        store.corrupt = true
        let controller = ProxyController(backend: backend, store: store)
        try controller.enable(port: 9190)
        #expect(store.quarantined)
        #expect(store.state?.services["wifi"] == wifiOriginal)
    }

    @Test func fileStoreQuarantinesCorruptFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sniffer-helper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SavedStateFileStore(url: directory.appendingPathComponent("helper-saved-proxies.plist"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: store.url)
        #expect(throws: (any Error).self) { try store.load() }

        let backend = makeBackend()
        let controller = ProxyController(backend: backend, store: store)
        #expect(try controller.restore())
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(FileManager.default.fileExists(atPath: store.quarantineURL.path))
        #expect(try store.load() == nil)
    }
}

struct HelperAutoProxyAndPolicyTests {
    @Test func detectsPACAndAutoDiscovery() throws {
        #expect(NetworkServiceProxies.autoProxyEnabled(in: ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://x/p.pac"]))
        #expect(NetworkServiceProxies.autoProxyEnabled(in: ["ProxyAutoDiscoveryEnable": 1]))
        #expect(!NetworkServiceProxies.autoProxyEnabled(in: ["ProxyAutoConfigEnable": 0, "HTTPEnable": 1]))

        let backend = makeBackend()
        let controller = ProxyController(backend: backend, store: MemoryStore())
        #expect(try controller.autoProxyEnabled() == false)
        backend.items[2].autoProxyEnabled = true // disabled service: ignored
        #expect(try controller.autoProxyEnabled() == false)
        backend.items[0].autoProxyEnabled = true
        #expect(try controller.autoProxyEnabled())
    }

    @Test func callerPolicyNeedsHardenedRuntimeWithoutGetTaskAllow() {
        #expect(CallerPolicy.isAcceptable(codeFlags: 0x10002, entitlements: nil))
        #expect(CallerPolicy.isAcceptable(codeFlags: 0x10002, entitlements: ["com.apple.security.get-task-allow": false]))
        #expect(!CallerPolicy.isAcceptable(codeFlags: 0x2, entitlements: nil))
        #expect(!CallerPolicy.isAcceptable(codeFlags: 0x10002, entitlements: ["com.apple.security.get-task-allow": true]))
    }
}

struct HelperSavedStateTests {
    @Test func fileStoreRoundTripWithPrivateMode() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sniffer-helper-tests-\(UUID().uuidString)")
            .appendingPathComponent("Sniffer")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let store = SavedStateFileStore(url: directory.appendingPathComponent("helper-saved-proxies.plist"))

        #expect(try store.load() == nil)
        let state = SavedProxyState(port: 9190, services: [
            "wifi": wifiOriginal,
            "eth": ServiceProxySettings(),
        ])
        try store.save(state)
        #expect(try store.load() == state)

        let fileMode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        #expect(directoryMode == 0o755)

        try store.delete()
        #expect(try store.load() == nil)
        try store.delete() // deleting twice is fine
    }

    @Test func dictionaryMappingKeepsUnrelatedKeysAndRemovesAbsentOnes() {
        let current: [String: Any] = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 9190,
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 9190,
            "ExceptionsList": ["*.local"], "ProxyAutoConfigEnable": 1, "ExcludeSimpleHostnames": 1,
        ]
        let saved = ServiceProxySettings(httpEnable: 0, exceptionsList: ["*.local", "a.test"])
        let merged = saved.merged(into: current)

        #expect((merged["HTTPEnable"] as? NSNumber)?.intValue == 0)
        #expect(merged["HTTPProxy"] == nil)
        #expect(merged["HTTPPort"] == nil)
        #expect(merged["HTTPSEnable"] == nil)
        #expect(merged["ExceptionsList"] as? [String] == ["*.local", "a.test"])
        #expect((merged["ProxyAutoConfigEnable"] as? NSNumber)?.intValue == 1)
        #expect((merged["ExcludeSimpleHostnames"] as? NSNumber)?.intValue == 1)
        #expect(ServiceProxySettings(dictionary: merged) == saved)
    }
}

struct HelperListenerCheckTests {
    @Test func findsOwnLoopbackListenerOnly() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(bound == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: address.sin_port))
        guard PortValidation.isValid(port) else { return } // ephemeral ports are always ≥ 1024

        #expect(!ListenerCheck.process(getpid(), listensOnLoopbackPort: port)) // bound, not listening yet
        #expect(listen(fd, 1) == 0)
        #expect(ListenerCheck.process(getpid(), listensOnLoopbackPort: port))
        #expect(!ListenerCheck.process(getpid(), listensOnLoopbackPort: port == 65535 ? port - 1 : port + 1))
        #expect(!ListenerCheck.process(1, listensOnLoopbackPort: port)) // launchd: not ours
    }
}
