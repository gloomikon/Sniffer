import Darwin
import Foundation
import Testing
@testable import SnifferControl
@testable import SnifferMCPServer

@Suite("Line splitting and params")
struct LineSplittingTests {
    @Test func splitsOnNewlineOnly() {
        var splitter = LineSplitter(maxLineBytes: 1000)
        let tricky = "{\"a\":\"x\u{2028}y\u{2029}z\u{85}w\"}"
        splitter.append(Data((tricky + "\n" + "second\n" + "par").utf8))
        #expect(splitter.next() == .line(Data(tricky.utf8)))
        #expect(splitter.next() == .line(Data("second".utf8)))
        #expect(splitter.next() == nil)
        splitter.append(Data("tial\n".utf8))
        #expect(splitter.next() == .line(Data("partial".utf8)))
        #expect(splitter.next() == nil)
    }

    @Test func manySmallLinesAcrossChunks() {
        var splitter = LineSplitter(maxLineBytes: 100)
        var received: [String] = []
        let all = (0..<5000).map { "line \($0)\n" }.joined()
        let bytes = Array(all.utf8)
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 777, bytes.count)
            bytes[offset..<end].withUnsafeBytes { splitter.append($0) }
            while case .line(let data)? = splitter.next() { received.append(String(decoding: data, as: UTF8.self)) }
            offset = end
        }
        #expect(received.count == 5000)
        #expect(received.last == "line 4999")
    }

    @Test func oversizedLines() {
        var strict = LineSplitter(maxLineBytes: 4)
        strict.append(Data("toolong\nok\n".utf8))
        #expect(strict.next() == .oversized)

        var lenient = LineSplitter(maxLineBytes: 4, discardOversized: true)
        lenient.append(Data("toolong".utf8))
        #expect(lenient.next() == .oversized)
        lenient.append(Data("still going\nok\n".utf8))
        #expect(lenient.next() == .line(Data("ok".utf8)))
        lenient.append(Data("tail".utf8))
        #expect(lenient.next() == nil)
        #expect(lenient.finish() == Data("tail".utf8))
    }

    @Test func updateRuleRejectsBlankFields() throws {
        for field in ["folder", "name", "pattern", "source"] {
            let params: JSONValue = .object(["id": "r1", field: "  "])
            #expect(throws: DecodingError.self, "\(field)") { _ = try params.decode(as: UpdateRuleParams.self) }
        }
        let cleared: UpdateRuleParams = try (["id": "r1", "method": ""] as JSONValue).decode()
        #expect(cleared.method == "")
        let none: UpdateRuleParams = try (["id": 7, "name": nil] as JSONValue).decode()
        #expect(none.id == "7")
        #expect(none.name == nil)
        #expect(none.isEmpty)
    }
}

@Suite("MCP stdin")
struct MCPStdinTests {
    @Test func readsLinesFromDescriptorSplittingOnNewlineOnly() async throws {
        var fds: [Int32] = [-1, -1]
        #expect(pipe(&fds) == 0)
        let tricky = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":{\"s\":\"a\u{2028}b\"}}"
        let input = tricky + "\n" + String(repeating: "x", count: 300) + "\n" + "last-without-newline"
        let writer = fds[1]
        let data = Data(input.utf8)
        Thread.detachNewThread {
            data.withUnsafeBytes { _ = write(writer, $0.baseAddress, $0.count) }
            close(writer)
        }
        var lines: [String] = []
        for try await line in MCPServer.lines(fromFileDescriptor: fds[0], maxLineBytes: 200) { lines.append(line) }
        close(fds[0])
        #expect(lines == [tricky, MCPServer.oversizedLineMarker, "last-without-newline"])

        let server = MCPServer(client: FakeClient())
        let pong = try decodeResponse(try #require(await server.handle(line: tricky)))
        #expect(pong.outcome == .success([:]))
        let tooLarge = try decodeResponse(try #require(await server.handle(line: MCPServer.oversizedLineMarker)))
        guard case .failure(let error) = tooLarge.outcome else { Issue.record("expected error"); return }
        #expect(error.code == RPCError.invalidRequestCode)
    }
}

@Suite("Control server robustness", .serialized)
struct ControlServerRobustnessTests {
    @Test func capsInFlightRequestsPerConnection() async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        let server = ControlServer(socketPath: socket.path, handler: TestHandler())
        try server.start()
        defer { server.stop() }

        let connection = try RawConnection(path: socket.path)
        let requests = (1...10).map { #"{"jsonrpc":"2.0","id":\#($0),"method":"slow"}"# + "\n" }.joined()
        try connection.send(requests)
        let result = connection.readLines(count: 10, timeout: 5)
        let responses = try result.lines.map(decodeResponse)
        #expect(responses.count == 10)
        let refused = responses.filter {
            if case .failure(let error) = $0.outcome { return error.code == RPCError.tooManyRequestsCode }
            return false
        }
        #expect(refused.count == 2)
        #expect(responses.filter { $0.outcome == .success("slow") }.count == 8)
    }

    @Test func stopClosesConnectionsWithRequestsInFlight() async throws {
        let socket = TempSocket()
        defer { socket.cleanUp() }
        let server = ControlServer(socketPath: socket.path, handler: TestHandler())
        try server.start()

        let connection = try RawConnection(path: socket.path)
        try connection.send(#"{"jsonrpc":"2.0","id":1,"method":"hang"}"# + "\n")
        shutdown(connection.fd, SHUT_WR)  // EOF while "hang" (5 s) is in flight
        try await Task.sleep(for: .milliseconds(100))

        let started = Date()
        server.stop()
        #expect(connection.waitForEOF(timeout: 2))
        #expect(Date().timeIntervalSince(started) < 2)
    }
}
