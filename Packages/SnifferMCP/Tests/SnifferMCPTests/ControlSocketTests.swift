import Darwin
import Foundation
import Testing
@testable import SnifferControl

@Suite("Control socket", .serialized)
struct ControlSocketTests {
    private func withServer(
        maxMessageBytes: Int = ControlLimits.maxMessageBytes,
        peerAuthorizer: @escaping @Sendable (uid_t) -> Bool = { $0 == getuid() },
        _ body: (ControlServer, TempSocket) async throws -> Void
    ) async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        let server = ControlServer(socketPath: socket.path, handler: TestHandler(), maxMessageBytes: maxMessageBytes, peerAuthorizer: peerAuthorizer)
        try server.start()
        defer { server.stop() }
        try await body(server, socket)
    }

    @Test func roundTrip() async throws {
        try await withServer { _, socket in
            let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
            let params: JSONValue = ["a": 1, "b": [true, nil, "x"], "c": ["d": 1.5]]
            let answer = try await client.call(method: "echo", params: params)
            #expect(answer == params)
        }
    }

    @Test func typedCallPreservesDTOs() async throws {
        struct EchoAll: ControlHandler {
            func handle(method: String, params: JSONValue) async throws -> JSONValue { params }
        }
        let socket = TempSocket()
        defer { socket.cleanUp() }
        let server = ControlServer(socketPath: socket.path, handler: EchoAll())
        try server.start()
        defer { server.stop() }

        let summary = RequestSummary(
            id: "7", method: "GET", url: "https://example.com/a", host: "example.com", status: 200,
            durationMs: 12, size: 34, clientApp: "iPhone 17 → Sprava", ruleBadges: ["Premium"],
            startedAt: Date(timeIntervalSince1970: 1_800_000_000.25)
        )
        let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
        let echoed = try await client.call(.listRequests, params: summary, as: RequestSummary.self)
        #expect(echoed == summary)
    }

    @Test func handlerErrorsBecomeRemoteErrors() async throws {
        try await withServer { _, socket in
            let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
            do {
                _ = try await client.call(method: "refuse", params: .null)
                Issue.record("expected an error")
            } catch let ControlClientError.remote(error) {
                #expect(error.code == RPCError.refusedCode)
                #expect(error.message.contains("Settings"))
            }
            do {
                _ = try await client.call(method: "nope", params: .null)
                Issue.record("expected an error")
            } catch let ControlClientError.remote(error) {
                #expect(error.code == RPCError.methodNotFoundCode)
            }
        }
    }

    @Test func clientReportsAppNotRunning() async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        let client = ControlClient(socketPath: socket.path, timeout: .seconds(1))
        await #expect(throws: ControlClientError.appNotRunning) {
            _ = try await client.call(method: "echo", params: .null)
        }
        #expect(ControlClientError.appNotRunning.description == "Sniffer is not running or MCP access is off in Sniffer → Settings.")
    }

    @Test func clientTimesOut() async throws {
        try await withServer { _, socket in
            let client = ControlClient(socketPath: socket.path, timeout: .milliseconds(300))
            let started = Date()
            await #expect(throws: ControlClientError.timedOut(seconds: 0.3)) {
                _ = try await client.call(method: "hang", params: .null)
            }
            #expect(Date().timeIntervalSince(started) < 2)
        }
    }

    @Test func permissionsAndCleanup() async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        let server = ControlServer(socketPath: socket.path, handler: TestHandler())
        try server.start()
        #expect(server.isRunning)

        var status = stat()
        #expect(lstat(socket.directory, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o700)
        #expect(lstat(socket.path, &status) == 0)
        #expect(status.st_mode & S_IFMT == S_IFSOCK)
        #expect(status.st_mode & 0o077 == 0)

        server.stop()
        #expect(!server.isRunning)
        #expect(lstat(socket.path, &status) != 0)
        server.stop()  // idempotent
    }

    @Test func tightensLooseDirectoryPermissions() async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        try FileManager.default.createDirectory(atPath: socket.directory, withIntermediateDirectories: true)
        chmod(socket.directory, 0o755)
        let server = ControlServer(socketPath: socket.path, handler: TestHandler())
        try server.start()
        defer { server.stop() }
        var status = stat()
        #expect(lstat(socket.directory, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o700)
    }

    @Test func removesStaleSocketThatIsOurs() async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        try ControlServer.prepareDirectory(socket.directory)
        // A socket file left by a crashed instance: bound, never listening, fd closed.
        let fd = try UnixSocket.makeSocket()
        try UnixSocket.bind(fd, path: socket.path)
        close(fd)
        #expect(FileManager.default.fileExists(atPath: socket.path))

        let server = ControlServer(socketPath: socket.path, handler: TestHandler())
        try server.start()
        defer { server.stop() }
        let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
        #expect(try await client.call(method: "fast", params: .null) == "fast")
    }

    @Test func refusesLiveSocket() async throws {
        try await withServer { _, socket in
            let second = ControlServer(socketPath: socket.path, handler: TestHandler())
            #expect(throws: ControlServer.StartError.alreadyRunning) { try second.start() }
            // The first server still serves.
            let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
            let answer = try await client.call(method: "fast", params: .null)
            #expect(answer == "fast")
        }
    }

    @Test func refusesNonSocketFile() async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        try ControlServer.prepareDirectory(socket.directory)
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: socket.path))
        let server = ControlServer(socketPath: socket.path, handler: TestHandler())
        #expect {
            try server.start()
        } throws: { error in
            if case ControlServer.StartError.unsafePath = error { return true }
            return false
        }
        #expect(try String(contentsOfFile: socket.path, encoding: .utf8) == "keep me")
    }

    @Test func refusesTooLongPath() {
        let server = ControlServer(socketPath: "/tmp/" + String(repeating: "x", count: 120), handler: TestHandler())
        #expect(throws: ControlServer.StartError.self) { try server.start() }
    }

    @Test func peerCheckSeesOurUIDAndCanReject() async throws {
        let seen = Box<[uid_t]>([])
        try await withServer(peerAuthorizer: { uid in
            seen.mutate { $0.append(uid) }
            return uid == getuid()
        }) { _, socket in
            let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
            let answer = try await client.call(method: "fast", params: .null)
            #expect(answer == "fast")
        }
        #expect(seen.value == [getuid()])

        try await withServer(peerAuthorizer: { _ in false }) { _, socket in
            let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
            await #expect(throws: ControlClientError.connectionClosed) {
                _ = try await client.call(method: "fast", params: .null)
            }
        }
    }

    @Test func oversizedMessageClosesConnection() async throws {
        try await withServer(maxMessageBytes: 1024) { _, socket in
            let connection = try RawConnection(path: socket.path)
            try connection.send(Data(repeating: UInt8(ascii: "a"), count: 4096))
            let result = connection.readLines(count: 1)
            #expect(result.lines.count == 1)
            let response = try decodeResponse(result.lines[0])
            guard case .failure(let error) = response.outcome else { Issue.record("expected error"); return }
            #expect(error.code == RPCError.invalidRequestCode)
            #expect(error.message.contains("too large"))
            #expect(connection.waitForEOF())
        }
    }

    @Test func oversizedResponseBecomesError() async throws {
        try await withServer(maxMessageBytes: 1024) { _, socket in
            let client = ControlClient(socketPath: socket.path, timeout: .seconds(5))
            do {
                _ = try await client.call(method: "big", params: .null)
                Issue.record("expected an error")
            } catch let ControlClientError.remote(error) {
                #expect(error.code == RPCError.internalErrorCode)
                #expect(error.message.contains("too large"))
            }
        }
    }

    @Test func garbageClosesConnection() async throws {
        try await withServer { _, socket in
            let connection = try RawConnection(path: socket.path)
            try connection.send("hello there\n")
            let result = connection.readLines(count: 1)
            let response = try decodeResponse(try #require(result.lines.first))
            guard case .failure(let error) = response.outcome else { Issue.record("expected error"); return }
            #expect(error.code == RPCError.parseErrorCode)
            #expect(connection.waitForEOF())
        }
    }

    @Test func requestsOnOneConnectionRunConcurrently() async throws {
        try await withServer { _, socket in
            let connection = try RawConnection(path: socket.path)
            try connection.send(#"{"jsonrpc":"2.0","id":1,"method":"slow"}"# + "\n" + #"{"jsonrpc":"2.0","id":2,"method":"fast"}"# + "\n")
            let result = connection.readLines(count: 2)
            #expect(result.lines.count == 2)
            let first = try decodeResponse(result.lines[0])
            let second = try decodeResponse(result.lines[1])
            #expect(first.id == 2)
            #expect(first.outcome == .success("fast"))
            #expect(second.id == 1)
            #expect(second.outcome == .success("slow"))
        }
    }

    @Test func pendingResponsesSurviveHalfClose() async throws {
        try await withServer { _, socket in
            let connection = try RawConnection(path: socket.path)
            try connection.send(#"{"jsonrpc":"2.0","id":"a","method":"slow"}"# + "\n")
            shutdown(connection.fd, SHUT_WR)
            let result = connection.readLines(count: 1)
            #expect(try decodeResponse(try #require(result.lines.first)).outcome == .success("slow"))
        }
    }

    @Test func manyClientsInParallel() async throws {
        try await withServer { _, socket in
            let client = ControlClient(socketPath: socket.path, timeout: .seconds(10))
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<12 {
                    group.addTask {
                        let value = try await client.call(method: "echo", params: ["n": .int(index)])
                        #expect(value == ["n": .int(index)])
                    }
                }
                try await group.waitForAll()
            }
        }
    }
}
