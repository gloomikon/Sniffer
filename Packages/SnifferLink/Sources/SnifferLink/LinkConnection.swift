import Foundation
import Network
import Security
import Synchronization

public enum LinkError: Error, Sendable, Equatable {
    case closed
    case tooLarge
    case badMessage
    case notReady(String)
}

/// Encrypted with the key from the pairing code: a peer without it can't finish the handshake, in either direction.
enum LinkParameters {
    static let serviceType = "_sniffer-link._tcp"

    static func make(key: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("sniffer".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as dispatch_data_t, identity as dispatch_data_t)
        // Pre-shared keys work with TLS 1.2 only here. Only suites that need the key are offered.
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)

        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        // Notices a phone that left the network.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // The phone's proxy is Sniffer itself.
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }
}

/// Length-prefixed property lists over an encrypted connection.
public final class LinkConnection: Sendable {
    /// The biggest message is the list of agent-made rules with their Map Local bodies.
    static let maxFrame = 64 * 1024 * 1024

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "sniffer.link")
    private let ready = Mutex<CheckedContinuation<Void, any Error>?>(nil)

    init(_ connection: NWConnection) { self.connection = connection }

    /// To the Mac in `code`, wherever it is on the local network now.
    public convenience init(to code: PairingCode) {
        let endpoint = NWEndpoint.service(name: code.service, type: LinkParameters.serviceType, domain: "local.", interface: nil)
        self.init(NWConnection(to: endpoint, using: LinkParameters.make(key: code.key)))
    }

    convenience init(port: NWEndpoint.Port, key: Data) {
        self.init(NWConnection(host: "127.0.0.1", port: port, using: LinkParameters.make(key: key)))
    }

    /// Returns when the encrypted connection is up. Gives up after `timeout`: a Mac that is off never answers.
    public func open(timeout: Duration = .seconds(10)) async throws {
        let watchdog = Task { [self] in
            try await Task.sleep(for: timeout)
            cancelOpening()
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ready.withLock { $0 = continuation }
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: self?.finishOpening(.success(()))
                    case .failed(let error):
                        self?.finishOpening(.failure(LinkError.notReady("\(error)")))
                        self?.connection.cancel()
                    case .cancelled: self?.finishOpening(.failure(LinkError.closed))
                    default: break
                    }
                }
                connection.start(queue: queue)
                // Cancelled before the continuation was there.
                if Task.isCancelled { cancelOpening() }
            }
        } onCancel: {
            cancelOpening()
        }
    }

    /// A connection cancelled before it started reports nothing, so this answers for it.
    private func cancelOpening() {
        connection.cancel()
        finishOpening(.failure(LinkError.closed))
    }

    private func finishOpening(_ result: Result<Void, any Error>) {
        ready.withLock { continuation in
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    /// Returns when the system took the data, so a sender that awaits it never piles up messages in memory.
    public func send(_ message: LinkMessage) async throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(message)
        guard data.count <= Self.maxFrame else { throw LinkError.tooLarge }
        var frame = Data(capacity: data.count + 4)
        withUnsafeBytes(of: UInt32(data.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(data)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// The next message. Call from one task at a time.
    public func receive() async throws -> LinkMessage {
        let header = try await read(4)
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= Self.maxFrame else {
            close()
            throw LinkError.tooLarge
        }
        do {
            return try PropertyListDecoder().decode(LinkMessage.self, from: try await read(length))
        } catch is DecodingError {
            close()
            throw LinkError.badMessage
        }
    }

    private func read(_ count: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let data, data.count == count {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: error ?? LinkError.closed)
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    public func close() { connection.cancel() }
}

/// The Mac's side: visible on the local network under the code's random name.
public final class LinkListener: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "sniffer.link.listener")
    private let open = Atomic(0)
    /// The phone's app and its extension, and one of each that has not noticed it was replaced.
    static let maxConnections = 4

    /// - Parameter advertises: off in tests, which connect to `port` directly.
    public init(code: PairingCode, advertises: Bool = true) throws {
        let parameters = LinkParameters.make(key: code.key)
        parameters.includePeerToPeer = false
        listener = try NWListener(using: parameters)
        if advertises { listener.service = NWListener.Service(name: code.service, type: LinkParameters.serviceType) }
    }

    var port: NWEndpoint.Port? { listener.port }

    public enum State: Sendable, Equatable {
        case listening
        case failed(String)
    }

    /// `serve` runs once per connection that proved it has the key; the connection closes when it returns.
    public func start(state: @escaping @Sendable (State) -> Void, serve: @escaping @Sendable (LinkConnection) async -> Void) {
        listener.stateUpdateHandler = {
            switch $0 {
            case .ready: state(.listening)
            case .failed(let error), .waiting(let error): state(.failed("\(error)"))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] raw in
            guard let self, self.open.add(1, ordering: .relaxed).oldValue < Self.maxConnections else {
                self?.open.subtract(1, ordering: .relaxed)
                raw.cancel()
                return
            }
            Task {
                let connection = LinkConnection(raw)
                if (try? await connection.open()) != nil { await serve(connection) }
                connection.close()
                self.open.subtract(1, ordering: .relaxed)
            }
        }
        listener.start(queue: queue)
    }

    public func stop() { listener.cancel() }
}
