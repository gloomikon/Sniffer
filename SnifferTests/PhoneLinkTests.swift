import Foundation
import SnifferControl
import SnifferCore
import SnifferLink
import SnifferRules
import Testing
@testable import Sniffer

/// The Mac side end to end: a phone connects over the real encrypted link, an agent uses the control methods.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct PhoneLinkTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "phone-link-\(UUID().uuidString)")

    private func make() -> (PhoneLink, AppControlHandler) {
        let phone = PhoneLink(directory: root.appending(path: "Phone"))
        let bridge = MCPBridge(store: TrafficStore(), rules: RulesController(root: root.appending(path: "Rules")), settings: AppSettings(), phone: phone)
        return (phone, AppControlHandler(bridge: bridge))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }

    private func exchange(_ id: Int, touchedByAgent: Bool = false) -> LinkExchange {
        LinkExchange(
            recording: "1700000000000", id: id, startedAt: .now, method: "GET", url: "https://api.example.com/v1/me?token=abcdef123456",
            status: 200, failure: nil, duration: 0.2, rewrites: touchedByAgent ? ["Old name"] : [], touchedByAgent: touchedByAgent,
            requestHeaders: [.init(name: "Authorization", value: "Bearer very-secret-value")],
            responseHeaders: [.init(name: "Content-Type", value: "application/json")],
            requestBody: Data(), requestSize: 0, responseBody: Data(#"{"plan":"free"}"#.utf8), responseSize: 15
        )
    }

    @Test func anUnpairedMacDoesNotListen() {
        let (phone, _) = make()
        phone.start()
        #expect(phone.status == .off)
        #expect(!phone.isPaired)
    }

    @Test func anAgentSeesPhoneTrafficAndItsRewriteReachesThePhone() async throws {
        let (phone, agent) = make()
        phone.pair()
        defer { phone.unpair() }
        let code = try #require(phone.codeToScan)
        let file = root.appending(path: "Phone/pairing.json")
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        let connection = LinkConnection(to: code)
        try await connection.open()
        defer { connection.close() }
        try await connection.send(.hello(device: "Test Phone", recording: "1700000000000"))
        #expect(try await connection.receive() == .have(recording: "1700000000000", ids: []))
        #expect(phone.codeToScan == nil)
        try await connection.send(.exchange(exchange(1)))
        try await connection.send(.exchange(exchange(1)))
        try await connection.send(.exchange(exchange(2, touchedByAgent: true)))
        try await connection.send(.encrypted(recording: "1700000000000", hosts: ["bank.example.org": 3]))
        try await waitUntil { phone.trafficForAgents().count == 3 }

        let list = try await agent.handle(method: "list_requests", params: ["app": "paired"]).decode(as: [RequestSummary].self)
        #expect(Set(list.map(\.method)) == ["GET", "CONNECT"])
        #expect(list.contains { $0.host == "bank.example.org" })
        let detail = try await agent.handle(method: "get_request", params: ["id": .string(String(PhoneLink.firstID))])
        let text = String(decoding: try JSONEncoder().encode(detail), as: UTF8.self)
        #expect(text.contains("free"))
        #expect(!text.contains("very-secret-value"))
        #expect(!text.contains("abcdef123456"))
        let withheld = try await agent.handle(method: "get_request", params: ["id": .string(String(PhoneLink.firstID + 1))]).decode(as: RequestDetail.self)
        #expect(withheld.responseBody == nil)
        #expect(withheld.summary.url == "withheld")
        await #expect(throws: ControlError.self) {
            try await agent.handle(method: "test_script", params: ["source": "function onRequest(){}", "request_id": .string(String(PhoneLink.firstID + 1))])
        }

        // Made before the phone's app is there: it waits.
        let made = try await agent.handle(method: "create_map_local", params: [
            "device": "iphone", "folder": "App", "name": "Premium", "pattern": "https://api.example.com/v1/me*", "status": 200, "body": #"{"plan":"premium"}"#,
        ]).decode(as: RuleDTO.self)
        #expect(made.device == .iphone)
        #expect(made.enabled == false)
        #expect(made.delivery?.contains("Waiting") == true)
        #expect(made.delivery?.contains("api.example.com stays encrypted") == true)

        let phoneStore = try RuleStore(root: root.appending(path: "OnThePhone"), watch: false)
        func sendRules() async throws {
            try await connection.send(.rules(phoneStore.agentRules(), decrypted: ["*.example.com"], mayEnable: false))
        }
        func applyEdits() async throws {
            guard case .edits(let edits) = try await connection.receive() else { return #expect(Bool(false), "expected edits") }
            let (done, refused) = AgentEdits.apply(edits, to: phoneStore, mayEnable: false)
            try await connection.send(.edited(done: done, refused: refused))
            try await sendRules()
        }
        try await sendRules()
        // Changed twice while the first version is on its way.
        for body in ["one", "two"] {
            _ = try await agent.handle(method: "update_rule", params: ["id": .string(made.id), "body": .string(body)])
        }
        try await applyEdits()
        if phone.rules?.isWaiting(made.id) != false { try? await Task.sleep(for: .milliseconds(200)) }
        if phone.rules?.isWaiting(made.id) == true { try await applyEdits() }
        try await waitUntil { phone.rules?.isWaiting(made.id) == false }
        #expect(phoneStore.content(ofRule: made.id) == Data("two".utf8))

        let listing = try await agent.handle(method: "list_rules", params: .null).decode(as: RulesListing.self)
        #expect(listing.iphone?.connected == true)
        #expect(listing.rules.first?.delivery == "On the iPhone, switched off: the owner turns it on in Sniffer, Rewrites.")
        await #expect(throws: ControlError.self) {
            try await agent.handle(method: "toggle_rule", params: ["id": .string(made.id), "enabled": true])
        }

        phone.unpair()
        await #expect(throws: (any Error).self) { while true { _ = try await connection.receive() } }
        #expect(phone.trafficForAgents().isEmpty)
        #expect(phone.rules?.store.agentRules().isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
