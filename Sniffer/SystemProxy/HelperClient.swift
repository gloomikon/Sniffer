import Foundation

enum HelperClientError: Error, LocalizedError, Equatable {
    /// The helper is not installed, not running, or rejected this build (e.g. the app was rebuilt: reinstall it).
    case unavailable(String)
    /// The helper answered with an error.
    case helper(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail): "The Sniffer helper is not available: \(detail)"
        case .helper(let message): message
        }
    }
}

struct HelperStatus: Equatable, Sendable {
    var proxyEnabled: Bool
    var port: Int?
    /// An enabled network service uses a PAC file or auto-discovery; macOS may route around Sniffer.
    var pacEnabled: Bool = false
}

/// Async client for the root helper over NSXPC (`.privileged` Mach service).
///
/// Keep one instance alive while the system proxy is on: the helper restores the previous proxy settings as soon
/// as the connection that enabled it drops (quit, crash, `invalidate()`).
@MainActor
final class HelperClient {
    /// Called on the main actor when the connection drops (helper crashed or was unloaded, or rejected us).
    /// Any proxy this client enabled has been (or is being) restored by the helper.
    var onConnectionDrop: (() -> Void)?

    private var connection: NSXPCConnection?
    /// A helper that never answers (hung, or a Mach lookup that never fails) must not hang the UI.
    nonisolated static let callTimeout: TimeInterval = 10

    init() {}

    // MARK: - API

    func version() async throws -> String {
        try await call { proxy, done in
            proxy.version { done(.success($0)) }
        }
    }

    /// True when a helper answers and accepts this build.
    func isInstalled() async -> Bool {
        (try? await version()) != nil
    }

    /// True when the helper is missing, rejects this build or reports another protocol version.
    func needsInstall() async -> Bool {
        guard let version = try? await version() else { return true }
        return version != HelperConstants.version
    }

    /// Points the system web proxies at 127.0.0.1:`port`. Sniffer must already listen on that port.
    func enable(port: Int) async throws {
        try await callWithError { proxy, done in proxy.enableProxy(port: port, reply: done) }
    }

    func disable() async throws {
        try await callWithError { proxy, done in proxy.disableProxy(reply: done) }
    }

    func status() async throws -> HelperStatus {
        try await call { proxy, done in
            proxy.status { enabled, port, pac in
                done(.success(HelperStatus(proxyEnabled: enabled, port: enabled ? port : nil, pacEnabled: pac)))
            }
        }
    }

    /// Restores proxy settings, removes the helper's files and unloads it. No admin prompt.
    func uninstall() async throws {
        try await callWithError { proxy, done in proxy.uninstall(reply: done) }
        invalidate()
    }

    /// Drops the connection. If this client enabled the proxy, the helper restores the previous settings.
    func invalidate() {
        connection?.invalidate()
        connection = nil
    }

    // MARK: - Connection

    private func currentConnection() -> NSXPCConnection {
        if let connection { return connection }
        let connection = NSXPCConnection(machServiceName: HelperConstants.machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: SnifferHelperProtocol.self)
        // These run on an XPC queue: explicitly @Sendable so they are not inferred as main-actor isolated.
        let id = ObjectIdentifier(connection)
        let dropped: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.connectionDropped(id) }
        }
        connection.invalidationHandler = dropped
        connection.interruptionHandler = dropped
        connection.resume()
        self.connection = connection
        return connection
    }

    private func connectionDropped(_ id: ObjectIdentifier) {
        guard let connection, ObjectIdentifier(connection) == id else { return }
        connection.invalidate()
        self.connection = nil
        onConnectionDrop?()
    }

    private func call<T: Sendable>(
        _ body: @escaping @Sendable (SnifferHelperProtocol, @escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        let connection = currentConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.callTimeout) {
                once.resume(.failure(HelperClientError.unavailable("the helper did not answer in time")))
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                once.resume(.failure(HelperClientError.unavailable(error.localizedDescription)))
            }
            guard let helper = proxy as? SnifferHelperProtocol else {
                once.resume(.failure(HelperClientError.unavailable("unexpected proxy object")))
                return
            }
            body(helper) { once.resume($0) }
        }
    }

    private func callWithError(
        _ body: @escaping @Sendable (SnifferHelperProtocol, @escaping @Sendable (String?) -> Void) -> Void
    ) async throws {
        let message: String? = try await call { proxy, done in
            body(proxy) { done(.success($0)) }
        }
        if let message { throw HelperClientError.helper(message) }
    }
}

/// XPC may call either the reply or the error handler; make sure the continuation resumes exactly once.
private nonisolated final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
