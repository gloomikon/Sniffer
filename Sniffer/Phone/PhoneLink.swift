import Foundation
import Observation
import SnifferCore
import SnifferLink
import SnifferRules

/// The paired iPhone: receives its traffic for agents, and delivers the rewrites agents make for it.
@Observable
final class PhoneLink {
    enum Status: Equatable {
        case off
        case waiting
        case connected
        case failed(String)
    }

    private(set) var status = Status.off
    /// Why pairing could not start.
    private(set) var pairingFailure: String?
    /// Agent edits the phone has not received yet.
    private(set) var waitingEdits = 0
    /// Shown as a QR code until a phone connects with it.
    private(set) var codeToScan: PairingCode?
    /// Nil until a phone connected for the first time.
    private(set) var phoneName: String?
    private(set) var lastSeen: Date?
    private(set) var decryptedDomains: [String] = []
    /// The owner's setting on the phone.
    private(set) var mayEnableRules = false
    var isPaired: Bool { saved != nil }
    var requestCount: Int { exchanges.count }

    @ObservationIgnored let rules: PhoneRules?

    private struct Saved: Codable {
        var code: PairingCode
        var phoneName: String?
        var lastSeen: Date?
        var decryptedDomains: [String]?
        var mayEnableRules: Bool?
    }

    private struct Key: Hashable {
        var recording: String
        var id: Int
    }

    /// Phone exchanges get their own ids, far from the Mac's.
    nonisolated static let firstID = 1_000_000_000
    private static let maxExchanges = 3000
    private static let maxBytes = 200 * 1024 * 1024

    private var saved: Saved?
    @ObservationIgnored private var listener: LinkListener?
    @ObservationIgnored private var listenerFailure: String?
    /// By arrival. In memory only.
    private var exchanges: [Exchange] = []
    @ObservationIgnored private var ids: [Key: Int] = [:]
    @ObservationIgnored private var touchedByAgent: Set<Int> = []
    @ObservationIgnored private var bytes = 0
    @ObservationIgnored private var nextID = PhoneLink.firstID
    @ObservationIgnored private var encrypted: (recording: String, hosts: [String: Int])?
    /// Open connections; the one from the phone's app also takes rule edits.
    private var connections: [ObjectIdentifier: LinkConnection] = [:]
    @ObservationIgnored private var rulesConnection: LinkConnection?
    /// One batch of edits at a time: the next one builds on what the phone answers.
    @ObservationIgnored private var isAwaitingAnswer = false

    private let file: URL

    init(directory: URL) {
        file = directory.appending(path: "pairing.json")
        rules = try? PhoneRules(directory: directory)
        saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        phoneName = saved?.phoneName
        lastSeen = saved?.lastSeen
        decryptedDomains = saved?.decryptedDomains ?? []
        mayEnableRules = saved?.mayEnableRules ?? false
        waitingEdits = rules?.waitingCount ?? 0
    }

    // MARK: Pairing

    /// Listens for the paired phone. Does nothing before pairing: an unpaired Mac opens no port.
    func start() {
        guard listener == nil, let code = saved?.code else { return }
        if phoneName == nil { codeToScan = code }
        do {
            let listener = try LinkListener(code: code)
            listener.start(
                state: { [weak self] state in Task { @MainActor in self?.listenerChanged(state, listener: listener) } },
                serve: { [weak self] connection in await self?.serve(connection, code: code) }
            )
            self.listener = listener
            updateStatus()
        } catch {
            status = .failed("\(error)")
        }
    }

    func stop() {
        listener?.stop()
        listener = nil
        listenerFailure = nil
        for connection in connections.values { connection.close() }
        connections = [:]
        rulesConnection = nil
        status = .off
    }

    /// Makes a new code; the phone paired before stops working.
    func pair() {
        unpair()
        saved = Saved(code: .generate(macName: Host.current().localizedName ?? "Mac"))
        do {
            try save()
        } catch {
            saved = nil
            pairingFailure = "The pairing could not be saved. \(error.localizedDescription)"
            return
        }
        start()
    }

    func unpair() {
        stop()
        saved = nil
        pairingFailure = nil
        codeToScan = nil
        phoneName = nil
        lastSeen = nil
        decryptedDomains = []
        mayEnableRules = false
        rules?.reset()
        waitingEdits = 0
        try? FileManager.default.removeItem(at: file)
        clearTraffic()
        ids = [:]
    }

    /// The key is a secret for this user only. A file, not the Keychain: an ad-hoc signed app would ask for the login
    /// password after every install.
    private func save() throws {
        guard let saved else { return }
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let new = directory.appending(path: "pairing.new")
        try? FileManager.default.removeItem(at: new)
        guard FileManager.default.createFile(atPath: new.path, contents: try JSONEncoder().encode(saved), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(new.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func listenerChanged(_ state: LinkListener.State, listener: LinkListener) {
        guard listener === self.listener else { return }
        switch state {
        case .listening:
            listenerFailure = nil
            updateStatus()
        case .failed(let reason):
            listenerFailure = reason
            updateStatus()
            // No network yet, or access to the local network was just allowed.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.listener === listener, self.listenerFailure != nil else { return }
                self.stop()
                // Shown until the new listener works.
                self.listenerFailure = reason
                self.start()
            }
        }
    }

    private func updateStatus() {
        guard listener != nil else { return }
        status = !connections.isEmpty ? .connected : listenerFailure.map(Status.failed) ?? .waiting
    }

    // MARK: Connection

    private func serve(_ connection: LinkConnection, code: PairingCode) async {
        // Unpaired while the handshake ran.
        guard saved?.code == code else { return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        updateStatus()
        defer {
            connections[id] = nil
            if rulesConnection === connection { rulesConnection = nil }
            seen()
            updateStatus()
        }
        do {
            guard case .hello(let device, let recording) = try await connection.receive(), connections[id] === connection else { return }
            phoneName = String(device.prefix(80))
            codeToScan = nil
            seen()
            if let recording {
                try await connection.send(.have(recording: recording, ids: ids.keys.filter { $0.recording == recording }.map(\.id)))
            }
            while true {
                let message = try await connection.receive()
                // Unpaired while it was on its way.
                guard connections[id] === connection else { return }
                switch message {
                case .exchange(let exchange): add(exchange)
                case .encrypted(let recording, let hosts): addEncrypted(hosts, recording: recording)
                case .rules(let list, let decrypted, let mayEnable):
                    mayEnableRules = mayEnable
                    rules?.received(list)
                    waitingEdits = rules?.waitingCount ?? 0
                    decryptedDomains = decrypted
                    if rulesConnection !== connection {
                        rulesConnection = connection
                        isAwaitingAnswer = false
                    }
                    seen()
                    try await sendEdits(on: connection)
                case .edited(let done, let refused):
                    // The phone's rules follow, and with them the edits made meanwhile go out.
                    isAwaitingAnswer = false
                    rules?.finished(done: done, refused: refused)
                    waitingEdits = rules?.waitingCount ?? 0
                case .hello, .have, .edits: return
                }
            }
        } catch {
            // The phone left; it connects again by itself.
        }
    }

    private func seen() {
        guard saved != nil else { return }
        lastSeen = .now
        saved?.phoneName = phoneName
        saved?.lastSeen = lastSeen
        saved?.decryptedDomains = decryptedDomains
        saved?.mayEnableRules = mayEnableRules
        try? save()
    }

    /// Call after an agent changed a rule in `rules`.
    func rulesEdited() {
        waitingEdits = rules?.waitingCount ?? 0
        guard let connection = rulesConnection else { return }
        Task { try? await sendEdits(on: connection) }
    }

    private func sendEdits(on connection: LinkConnection) async throws {
        guard !isAwaitingAnswer, let edits = rules?.edits(), !edits.isEmpty else { return }
        isAwaitingAnswer = true
        try await connection.send(.edits(edits))
    }

    // MARK: Traffic

    private func add(_ link: LinkExchange) {
        let key = Key(recording: link.recording, id: link.id)
        guard ids[key] == nil else { return }
        let url = URLComponents(string: link.url)
        var exchange = Exchange(
            id: nextID, kind: .http, startedAt: link.startedAt, method: link.method, url: link.url,
            host: url?.host ?? "", port: url?.port ?? (url?.scheme == "http" ? 80 : 443)
        )
        nextID += 1
        exchange.state = link.failure.map { .failed($0) } ?? .completed
        exchange.statusCode = link.status
        exchange.duration = link.duration.flatMap { (0...86_400).contains($0) ? $0 : nil }
        exchange.requestHeaders = link.requestHeaders.map { Header(name: $0.name, value: $0.value) }
        exchange.responseHeaders = link.responseHeaders.map { Header(name: $0.name, value: $0.value) }
        exchange.requestBody = Body(captured: link.requestBody, totalSize: link.requestSize)
        exchange.responseBody = Body(captured: link.responseBody, totalSize: link.responseSize)
        exchange.appliedRules = link.rewrites
        exchange.client = Self.client
        ids[key] = exchange.id
        if link.touchedByAgent { touchedByAgent.insert(exchange.id) }
        exchanges.append(exchange)
        bytes += Self.size(exchange)
        while exchanges.count > Self.maxExchanges || (bytes > Self.maxBytes && exchanges.count > 1) {
            let old = exchanges.removeFirst()
            bytes -= Self.size(old)
            touchedByAgent.remove(old.id)
        }
    }

    nonisolated private static let client = Client(pid: 0, name: "iPhone (paired)", device: nil, bundleIdentifier: nil, executablePath: "")

    private static func size(_ exchange: Exchange) -> Int { exchange.requestBody.data.count + exchange.responseBody.data.count }

    private func addEncrypted(_ hosts: [String: Int], recording: String) {
        encrypted = (recording, hosts)
    }

    /// `ids` stays: the phone must not send the same requests again.
    func clearTraffic() {
        exchanges = []
        encrypted = nil
        touchedByAgent = []
        bytes = 0
    }

    /// Requests, and one CONNECT per domain that stayed encrypted in the newest recording. Any order.
    func trafficForAgents() -> [Exchange] {
        guard isPaired else { return [] }
        guard let encrypted, let started = Double(encrypted.recording) else { return exchanges }
        let tunnels = encrypted.hosts.keys.sorted().enumerated().map { index, host in
            var exchange = Exchange(
                id: Self.firstID - 1 - index, kind: .tunnel, startedAt: Date(timeIntervalSince1970: started / 1000),
                method: "CONNECT", url: "\(host):443", host: host, port: 443
            )
            exchange.state = .completed
            exchange.client = Self.client
            return exchange
        }
        return exchanges + tunnels
    }

    func isTouchedByAgent(_ id: Int) -> Bool { touchedByAgent.contains(id) }
}
