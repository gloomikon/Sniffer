import Foundation
import Testing
@testable import SnifferControl
@testable import SnifferMCPServer

/// Records calls and answers with canned results.
final class FakeClient: ControlCalling {
    let calls = Box<[(method: String, params: JSONValue)]>([])
    let results: [String: JSONValue]
    let failure: ControlClientError?

    init(results: [String: JSONValue] = [:], failure: ControlClientError? = nil) {
        self.results = results
        self.failure = failure
    }

    func call(method: String, params: JSONValue) async throws -> JSONValue {
        calls.mutate { $0.append((method, params)) }
        if let failure { throw failure }
        return results[method] ?? ["ok": true]
    }
}

@Suite("MCP server")
struct MCPServerTests {
    private func request(_ id: Int, _ method: String, _ params: JSONValue? = nil) -> String {
        RPCRequest(id: .int(id), method: method, params: params).compactLine
    }

    private func respond(_ server: MCPServer, _ line: String) async throws -> RPCResponse {
        let output = try #require(await server.handle(line: line))
        #expect(!output.contains("\n"))
        return try decodeResponse(output)
    }

    private func result(_ response: RPCResponse) throws -> JSONValue {
        guard case .success(let value) = response.outcome else {
            Issue.record("expected success, got \(response.outcome)")
            throw CancellationError()
        }
        return value
    }

    private func error(_ response: RPCResponse) throws -> RPCError {
        guard case .failure(let error) = response.outcome else {
            Issue.record("expected error, got \(response.outcome)")
            throw CancellationError()
        }
        return error
    }

    @Test func initializeEchoesSupportedVersion() async throws {
        let server = MCPServer(client: FakeClient())
        for version in MCPServer.supportedProtocolVersions {
            let response = try await respond(server, request(1, "initialize", ["protocolVersion": .string(version), "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]]))
            let value = try result(response)
            #expect(value["protocolVersion"] == .string(version))
            #expect(value["serverInfo"]?["name"] == "sniffer")
            #expect(value["capabilities"]?["tools"] == [:])
            #expect(response.id == 1)
        }
        let fallback = try result(try await respond(server, request(2, "initialize", ["protocolVersion": "1999-01-01"])))
        #expect(fallback["protocolVersion"] == "2025-06-18")
    }

    @Test func notificationsGetNoResponse() async {
        let server = MCPServer(client: FakeClient())
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}"#) == nil)
        #expect(await server.handle(line: "   ") == nil)
    }

    @Test func pingAndUnknownMethod() async throws {
        let server = MCPServer(client: FakeClient())
        #expect(try result(try await respond(server, request(1, "ping"))) == [:])
        #expect(try error(try await respond(server, request(2, "resources/list"))).code == RPCError.methodNotFoundCode)
    }

    @Test func malformedLines() async throws {
        let server = MCPServer(client: FakeClient())
        let parse = try await respond(server, "{nope")
        #expect(parse.id == .null)
        #expect(try error(parse).code == RPCError.parseErrorCode)
        #expect(try error(try await respond(server, "[1,2]")).code == RPCError.invalidRequestCode)
        #expect(try error(try await respond(server, #"{"jsonrpc":"1.0","id":5,"method":"ping"}"#)).code == RPCError.invalidRequestCode)
    }

    @Test func toolsListDescribesEveryTool() async throws {
        let server = MCPServer(client: FakeClient())
        let value = try result(try await respond(server, request(1, "tools/list")))
        let tools = try #require(value["tools"]?.arrayValue)
        let names = tools.compactMap { $0["name"]?.stringValue }
        #expect(Set(names) == Set(ControlMethod.allCases.map(\.rawValue)))
        for tool in tools {
            #expect(tool["inputSchema"]?["type"] == "object")
            #expect((tool["description"]?.stringValue?.count ?? 0) > 80)
        }
        for name in ["create_map_local", "create_script", "update_rule"] {
            let description = tools.first { $0["name"]?.stringValue == name }?["description"]?.stringValue ?? ""
            #expect(description.contains("start disabled"), "\(name)")
            #expect(description.contains("masked"), "\(name)")
        }
        let toggle = tools.first { $0["name"] == "toggle_rule" }?["description"]?.stringValue ?? ""
        #expect(toggle.contains("refused"))
        #expect(tools.first { $0["name"] == "delete_rule" }?["annotations"]?["destructiveHint"] == true)
    }

    @Test func toolsCallForwardsNormalizedParams() async throws {
        let rows: JSONValue = [["id": "1", "url": "https://example.com/"]]
        let client = FakeClient(results: ["list_requests": rows])
        let server = MCPServer(client: client)

        let value = try result(try await respond(server, request(1, "tools/call", ["name": "list_requests", "arguments": ["host": "example", "limit": 9999, "status": 404]])))
        #expect(value["isError"] == false)
        let text = try #require(value["content"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(text == rows.prettyString())

        let call = try #require(client.calls.value.first)
        #expect(call.method == "list_requests")
        #expect(call.params["host"] == "example")
        #expect(call.params["limit"] == 500)
        #expect(call.params["status"] == "404")

        _ = try await respond(server, request(2, "tools/call", ["name": "list_requests"]))
        #expect(client.calls.value.last?.params["limit"] == 50)

        _ = try await respond(server, request(3, "tools/call", ["name": "get_request", "arguments": ["id": 42]]))
        let get = try #require(client.calls.value.last)
        #expect(get.params == ["id": "42", "include_bodies": true, "max_body_bytes": 65536])
    }

    @Test func createMapLocalDefaultsAndValidation() async throws {
        let client = FakeClient()
        let server = MCPServer(client: client)
        let good: JSONValue = [
            "folder": "Sprava — states", "name": "Premium", "pattern": "https://api.example.com/v1/subscription*",
            "method": "get", "status": 200, "headers": [["name": "Content-Type", "value": "application/json"]],
            "body": #"{"premium":true}"#,
        ]
        let ok = try result(try await respond(server, request(1, "tools/call", ["name": "create_map_local", "arguments": good])))
        #expect(ok["isError"] == false)
        let params = try #require(client.calls.value.last?.params)
        #expect(params["pattern_kind"] == "wildcard")
        #expect(params["method"] == "GET")
        let decoded: CreateMapLocalParams = try params.decode()
        #expect(decoded.headers == [HTTPHeader(name: "Content-Type", value: "application/json")])

        var missing = good.objectValue!
        missing["status"] = nil
        let bad = try result(try await respond(server, request(2, "tools/call", ["name": "create_map_local", "arguments": .object(missing)])))
        #expect(bad["isError"] == true)
        #expect(bad["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("missing `status`") == true)

        var wrongStatus = good.objectValue!
        wrongStatus["status"] = 42
        let bad2 = try result(try await respond(server, request(3, "tools/call", ["name": "create_map_local", "arguments": .object(wrongStatus)])))
        #expect(bad2["isError"] == true)
        #expect(client.calls.value.count == 1)
    }

    @Test func toolErrorsAreResultsNotProtocolErrors() async throws {
        let server = MCPServer(client: FakeClient(failure: .appNotRunning))
        let value = try result(try await respond(server, request(1, "tools/call", ["name": "list_rules", "arguments": [:]])))
        #expect(value["isError"] == true)
        #expect(value["content"]?.arrayValue?.first?["text"] == .string(ControlClientError.appNotRunning.description))

        let refused = MCPServer(client: FakeClient(failure: .remote(RPCError(code: RPCError.refusedCode, message: "Enabling agent rules is off"))))
        let refusedValue = try result(try await respond(refused, request(2, "tools/call", ["name": "toggle_rule", "arguments": ["id": "r1", "enabled": true]])))
        #expect(refusedValue["isError"] == true)
        #expect(refusedValue["content"]?.arrayValue?.first?["text"] == "Enabling agent rules is off")
    }

    @Test func unknownToolIsInvalidParams() async throws {
        let server = MCPServer(client: FakeClient())
        let response = try await respond(server, request(1, "tools/call", ["name": "rm_rf", "arguments": [:]]))
        #expect(try error(response).code == RPCError.invalidParamsCode)
    }

    @Test func scriptAPIIsPlainText() async throws {
        let server = MCPServer(client: FakeClient(results: ["get_script_api": ["text": "# Hooks\nonResponse(req, res)"]]))
        let value = try result(try await respond(server, request(1, "tools/call", ["name": "get_script_api"])))
        #expect(value["content"]?.arrayValue?.first?["text"] == "# Hooks\nonResponse(req, res)")
    }

    @Test func runLoopOverInMemoryPipes() async throws {
        let client = FakeClient(results: ["list_rules": ["folders": [], "rules": [], "agentMayEnableRules": false]])
        let server = MCPServer(client: client)
        let output = Box<[String]>([])
        let (lines, input) = AsyncStream<String>.makeStream()
        let lineList = [
            request(1, "initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]]),
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            request(2, "tools/list"),
            "this is not json",
            request(3, "tools/call", ["name": "list_rules", "arguments": [:]]),
            request(4, "ping"),
        ]
        for line in lineList { input.yield(line) }
        input.finish()

        try await server.run(lines: lines) { line in output.mutate { $0.append(line) } }

        let responses = try output.value.map(decodeResponse)
        #expect(responses.count == 5)  // the notification gets no answer
        let byID = Dictionary(responses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        #expect(try result(try #require(byID[1]))["serverInfo"]?["name"] == "sniffer")
        #expect(try result(try #require(byID[2]))["tools"]?.arrayValue?.count == ControlMethod.allCases.count)
        #expect(try error(try #require(byID[.null])).code == RPCError.parseErrorCode)
        #expect(try result(try #require(byID[3]))["isError"] == false)
        #expect(try result(try #require(byID[4])) == [:])
        #expect(client.calls.value.map(\.method) == ["list_rules"])
    }

    @Test func endToEndThroughRealSocket() async throws {
        struct RulesHandler: ControlHandler {
            func handle(method: String, params: JSONValue) async throws -> JSONValue {
                switch ControlMethod(rawValue: method) {
                case .createScript:
                    let p: CreateScriptParams = try params.decode()
                    let rule = RuleDTO(id: "r1", folder: p.folder, name: p.name, enabled: false, kind: .script, method: p.method,
                                       pattern: p.pattern, patternKind: p.patternKind, createdBy: .agent, script: .init(source: p.source))
                    return try JSONValue(encoding: rule)
                case .toggleRule:
                    throw ControlError.refused("Enabling agent rules is off in Sniffer → Settings.")
                default:
                    throw ControlError.methodNotFound(method)
                }
            }
        }
        let socket = TempSocket()
        defer { socket.cleanUp() }
        let control = ControlServer(socketPath: socket.path, handler: RulesHandler())
        try control.start()
        defer { control.stop() }
        let server = MCPServer(client: ControlClient(socketPath: socket.path, timeout: .seconds(5)))

        let created = try result(try await respond(server, request(1, "tools/call", ["name": "create_script", "arguments": [
            "folder": "Sprava — states", "name": "Premium", "pattern": "*/subscription", "source": "function onResponse(req, res) {}",
        ]])))
        #expect(created["isError"] == false)
        let text = try #require(created["content"]?.arrayValue?.first?["text"]?.stringValue)
        let rule = try ControlCoding.makeDecoder().decode(RuleDTO.self, from: Data(text.utf8))
        #expect(rule.enabled == false)
        #expect(rule.createdBy == .agent)

        let toggled = try result(try await respond(server, request(2, "tools/call", ["name": "toggle_rule", "arguments": ["id": "r1", "enabled": true]])))
        #expect(toggled["isError"] == true)
        #expect(toggled["content"]?.arrayValue?.first?["text"] == "Enabling agent rules is off in Sniffer → Settings.")
    }
}

extension RPCRequest {
    var compactLine: String {
        String(decoding: try! ControlCoding.makeEncoder().encode(self), as: UTF8.self)
    }
}
