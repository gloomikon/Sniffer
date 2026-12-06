import Darwin
import Foundation
import Synchronization

/// Listens on the control Unix socket and serves newline-delimited JSON-RPC 2.0 to `sniffer-mcp`.
///
/// Safety: the socket directory is 0700 and the socket 0600; every peer must have our uid
/// (`getpeereid`); an existing socket file is removed only if it is a socket we own that nobody
/// answers on. Messages over `maxMessageBytes` and lines that are not JSON-RPC close the connection.
/// Requests on one connection are handled concurrently; responses may arrive out of order.
///
/// Lifecycle: `start()` when the owner turns MCP access on, `stop()` when it is turned off and on quit.
/// While running, the accept thread keeps the server alive, so always call `stop()` explicitly.
public final class ControlServer: @unchecked Sendable {
    public enum StartError: Error, Equatable, CustomStringConvertible {
        case alreadyRunning
        /// Something that is not a socket we own sits at the socket path or its directory; refusing to touch it.
        case unsafePath(String)
        case system(String)

        public var description: String {
            switch self {
            case .alreadyRunning: "Another Sniffer instance is already serving the control socket."
            case .unsafePath(let reason): "Refusing to use the control socket path: \(reason)"
            case .system(let message): "Control socket error: \(message)"
            }
        }
    }

    public let socketPath: String
    public let maxMessageBytes: Int
    public let maxConnections: Int

    private let handler: any ControlHandler
    private let peerAuthorizer: @Sendable (uid_t) -> Bool
    private let lock = NSLock()

    // Guarded by `lock`.
    private var listenFD: Int32 = -1
    private var wakePipe: (read: Int32, write: Int32) = (-1, -1)
    private var socketIdentity: (dev: dev_t, ino: ino_t)?
    private var connections: [ObjectIdentifier: Connection] = [:]
    private var acceptDone: DispatchSemaphore?

    /// - Parameters:
    ///   - socketPath: defaults to `ControlPaths.defaultSocketPath`; tests pass a short temp path.
    ///   - peerAuthorizer: decides from the peer's uid; default accepts only our own uid.
    public init(
        socketPath: String = ControlPaths.defaultSocketPath,
        handler: any ControlHandler,
        maxMessageBytes: Int = ControlLimits.maxMessageBytes,
        maxConnections: Int = 16,
        peerAuthorizer: @escaping @Sendable (uid_t) -> Bool = { $0 == getuid() }
    ) {
        self.socketPath = socketPath
        self.handler = handler
        self.maxMessageBytes = maxMessageBytes
        self.maxConnections = maxConnections
        self.peerAuthorizer = peerAuthorizer
    }

    deinit { stop() }

    public var isRunning: Bool {
        lock.withLock { listenFD >= 0 }
    }

    public func start() throws {
        try lock.withLock {
            guard listenFD < 0 else { return }
            guard socketPath.utf8.count <= ControlLimits.maxSocketPathBytes else {
                throw StartError.unsafePath("path is longer than \(ControlLimits.maxSocketPathBytes) bytes")
            }
            let directory = (socketPath as NSString).deletingLastPathComponent
            try Self.prepareDirectory(directory)
            try Self.removeStaleSocket(at: socketPath)

            let fd: Int32
            do { fd = try UnixSocket.makeSocket() } catch { throw StartError.system("\(error)") }
            do {
                // umask is process-wide; 0077 only removes group/other bits, so a concurrent file
                // creation elsewhere in the app can only end up stricter, never looser.
                let previousMask = umask(0o077)
                defer { umask(previousMask) }
                try UnixSocket.bind(fd, path: socketPath)
                guard chmod(socketPath, 0o600) == 0 else {
                    let code = errno
                    unlink(socketPath)
                    throw UnixSocket.SystemError(operation: "chmod 0600", code: code)
                }
                guard listen(fd, 16) == 0 else { throw UnixSocket.SystemError(operation: "listen", code: errno) }
                guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
                    throw UnixSocket.SystemError(operation: "fcntl", code: errno)
                }
            } catch {
                close(fd)
                throw StartError.system("\(error)")
            }
            var status = stat()
            if lstat(socketPath, &status) == 0 { socketIdentity = (status.st_dev, status.st_ino) }

            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else {
                close(fd)
                unlink(socketPath)
                throw StartError.system("pipe: errno \(errno)")
            }
            _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
            wakePipe = (fds[0], fds[1])
            listenFD = fd

            let done = DispatchSemaphore(value: 0)
            acceptDone = done
            let thread = Thread { [self, fd, wake = fds[0]] in
                acceptLoop(listenFD: fd, wakeFD: wake)
                done.signal()
            }
            thread.name = "Sniffer control accept"
            thread.start()
        }
    }

    /// Stops listening, closes all connections and removes the socket file (only if it is still ours).
    public func stop() {
        let (fd, pipeFDs, done, identity, open): (Int32, (read: Int32, write: Int32), DispatchSemaphore?, (dev: dev_t, ino: ino_t)?, [Connection]) =
            lock.withLock {
                let result = (listenFD, wakePipe, acceptDone, socketIdentity, Array(connections.values))
                listenFD = -1
                wakePipe = (-1, -1)
                acceptDone = nil
                socketIdentity = nil
                connections.removeAll()
                return result
            }
        guard fd >= 0 else { return }
        var byte: UInt8 = 1
        _ = write(pipeFDs.write, &byte, 1)
        done?.wait()
        close(fd)
        close(pipeFDs.read)
        close(pipeFDs.write)
        if let identity {
            var status = stat()
            if lstat(socketPath, &status) == 0, status.st_dev == identity.dev, status.st_ino == identity.ino {
                unlink(socketPath)
            }
        }
        for connection in open { connection.forceClose() }
    }

    // MARK: - Filesystem checks

    static func prepareDirectory(_ directory: String) throws {
        var status = stat()
        if lstat(directory, &status) != 0 {
            let previousMask = umask(0o077)
            defer { umask(previousMask) }
            do {
                try FileManager.default.createDirectory(
                    atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw StartError.system("cannot create \(directory): \(error.localizedDescription)")
            }
            guard lstat(directory, &status) == 0 else { throw StartError.system("cannot stat \(directory)") }
        }
        guard (status.st_mode & S_IFMT) == S_IFDIR else { throw StartError.unsafePath("\(directory) is not a directory") }
        guard status.st_uid == getuid() else { throw StartError.unsafePath("\(directory) is owned by another user") }
        if (status.st_mode & 0o077) != 0 {
            guard chmod(directory, 0o700) == 0 else { throw StartError.unsafePath("cannot chmod 0700 \(directory)") }
        }
    }

    /// Removes an old socket file only if it is a socket, owned by us, and nothing answers on it.
    static func removeStaleSocket(at path: String) throws {
        var status = stat()
        guard lstat(path, &status) == 0 else {
            if errno == ENOENT { return }
            throw StartError.system("cannot stat \(path): errno \(errno)")
        }
        guard (status.st_mode & S_IFMT) == S_IFSOCK else { throw StartError.unsafePath("\(path) exists and is not a socket") }
        guard status.st_uid == getuid() else { throw StartError.unsafePath("\(path) is owned by another user") }

        let probe: Int32
        do { probe = try UnixSocket.makeSocket() } catch { throw StartError.system("\(error)") }
        defer { close(probe) }
        do {
            try UnixSocket.connect(probe, path: path)
            throw StartError.alreadyRunning
        } catch let error as UnixSocket.SystemError {
            // Only «nobody is listening» proves the socket is stale; anything else (EACCES, EAGAIN when the
            // backlog is full…) may mean a live server, so leave the file alone.
            guard error.code == ECONNREFUSED else { throw StartError.system("cannot probe existing socket: \(error)") }
            guard unlink(path) == 0 else { throw StartError.system("cannot remove stale socket: errno \(errno)") }
        }
    }

    // MARK: - Accept loop

    private func acceptLoop(listenFD: Int32, wakeFD: Int32) {
        var pollFDs = [pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0)]
        while true {
            let ready = poll(&pollFDs, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if pollFDs[1].revents != 0 { return }
            if pollFDs[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return }
            guard pollFDs[0].revents & Int16(POLLIN) != 0 else { continue }
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else {
                switch errno {
                case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                    // Out of descriptors/memory: the pending connection stays queued and poll would fire
                    // again at once. Back off instead of spinning.
                    usleep(100_000)
                default:
                    break
                }
                continue
            }
            UnixSocket.configure(client)
            // The listening socket is non-blocking; accepted sockets must block.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            UnixSocket.setSendTimeout(client, seconds: 10)

            guard let uid = UnixSocket.peerUID(client), peerAuthorizer(uid) else {
                close(client)
                continue
            }
            let connection = Connection(fd: client, server: self)
            let admitted: Bool = lock.withLock {
                guard self.listenFD >= 0, connections.count < maxConnections else { return false }
                connections[ObjectIdentifier(connection)] = connection
                return true
            }
            guard admitted else {
                close(client)
                continue
            }
            connection.start()
        }
    }

    fileprivate func connectionClosed(_ connection: Connection) {
        lock.withLock { _ = connections.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    fileprivate func dispatch(_ request: RPCRequest, on connection: Connection) {
        let handler = handler
        guard connection.beginRequest() else {
            if !request.isNotification {
                connection.send(RPCResponse(id: request.id ?? .null, error: RPCError(
                    code: RPCError.tooManyRequestsCode,
                    message: "Too many requests in flight on this connection (limit \(Connection.maxInFlight))."
                )))
            }
            return
        }
        Task.detached {
            defer { connection.endRequest() }
            let params = request.params ?? .null
            let response: RPCResponse
            let id = request.id ?? .null
            do {
                let result = try await handler.handle(method: request.method, params: params)
                response = RPCResponse(id: id, result: result)
            } catch let error as ControlError {
                response = RPCResponse(id: id, error: error.rpcError)
            } catch let error as RPCError {
                response = RPCResponse(id: id, error: error)
            } catch {
                response = RPCResponse(id: id, error: .internalError(String(describing: error)))
            }
            guard !request.isNotification else { return }
            connection.send(response)
        }
    }

    // MARK: - Connection

    fileprivate final class Connection: @unchecked Sendable {
        static let maxInFlight = 8

        private let fd: Int32
        private weak var server: ControlServer?
        private let maxMessageBytes: Int
        /// Serializes writes and the final close, so a write never reaches a closed (or reused) fd.
        /// `closed`, `forced` and `readerDone` are only touched on this queue.
        private let writeQueue = DispatchQueue(label: "Sniffer control connection writes")
        private var closed = false
        private var forced = false
        private var readerDone = false
        /// Requests still being handled; on a clean EOF their responses are written before closing.
        private let inFlight = DispatchGroup()
        private let inFlightCount = Mutex(0)

        init(fd: Int32, server: ControlServer) {
            self.fd = fd
            self.server = server
            self.maxMessageBytes = server.maxMessageBytes
        }

        func start() {
            let thread = Thread { [self] in readLoop() }
            thread.name = "Sniffer control connection"
            thread.start()
        }

        func beginRequest() -> Bool {
            let admitted = inFlightCount.withLock { count in
                guard count < Self.maxInFlight else { return false }
                count += 1
                return true
            }
            if admitted { inFlight.enter() }
            return admitted
        }

        func endRequest() {
            inFlightCount.withLock { $0 -= 1 }
            inFlight.leave()
        }

        /// Closes now, without waiting for in-flight requests (their answers are dropped).
        /// The fd itself is closed only once the reader thread no longer uses it.
        func forceClose() {
            writeQueue.sync {
                guard !closed else { return }
                forced = true
                if readerDone {
                    finishLocked()
                } else {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)  // wakes the reader, which then finishes
                }
            }
        }

        func send(_ response: RPCResponse) {
            let data: Data
            do {
                let encoded = try RPCLine.encode(response)
                if encoded.count > maxMessageBytes {
                    let error = RPCError.internalError("Response too large (\(encoded.count) bytes; limit \(maxMessageBytes)). Ask for less, e.g. a smaller max_body_bytes or limit.")
                    data = try RPCLine.encode(RPCResponse(id: response.id, error: error))
                } else {
                    data = encoded
                }
            } catch {
                return
            }
            writeQueue.async { [self] in
                guard !closed else { return }
                if (try? UnixSocket.writeAll(fd, data)) == nil {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                }
            }
        }

        /// writeQueue only.
        private func finishLocked() {
            guard !closed else { return }
            closed = true
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
            server?.connectionClosed(self)
        }

        private func readLoop() {
            var buffer = LineSplitter(maxLineBytes: maxMessageBytes)
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            var cleanEOF = false
            reading: while true {
                let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    cleanEOF = count == 0
                    break
                }
                chunk.withUnsafeBytes { buffer.append(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
                while let item = buffer.next() {
                    switch item {
                    case .oversized:
                        send(RPCResponse(id: .null, error: .invalidRequest("Message too large (limit \(maxMessageBytes) bytes)")))
                        break reading
                    case .line(let line):
                        if line.isBlankLine { continue }
                        guard let request = try? ControlCoding.makeDecoder().decode(RPCRequest.self, from: line) else {
                            send(RPCResponse(id: .null, error: .parseError("Not a JSON-RPC 2.0 request")))
                            break reading
                        }
                        guard request.jsonrpc == "2.0" else {
                            send(RPCResponse(id: request.id ?? .null, error: .invalidRequest("jsonrpc must be \"2.0\"")))
                            break reading
                        }
                        guard let server else { break reading }
                        server.dispatch(request, on: self)
                    }
                }
            }
            // The connection stays in `server.connections` until finished, so stop() can still close it.
            let waitForInFlight: Bool = writeQueue.sync {
                readerDone = true
                return cleanEOF && !forced
            }
            if waitForInFlight {
                inFlight.notify(queue: writeQueue) { [self] in finishLocked() }
            } else {
                writeQueue.async { [self] in finishLocked() }
            }
        }
    }
}
