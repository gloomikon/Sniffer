import Foundation
import Network
import SnifferRules
import Synchronization
import Testing
@testable import SnifferLink

@Suite(.timeLimit(.minutes(1))) struct LinkTests {
    let code = PairingCode.generate(macName: "Test Mac")

    @Test func pairingCodeSurvivesTheQR() throws {
        let odd = PairingCode(service: code.service, key: code.key, macName: "Анна’s Mac & co?")
        #expect(PairingCode(text: odd.text) == odd)
        #expect(code.key.count == 32)
        #expect(PairingCode.generate(macName: "").key != code.key)
        #expect(PairingCode(text: "https://example.com") == nil)
        #expect(PairingCode(text: code.text.replacingOccurrences(of: "k=", with: "k=00")) == nil)
        // 64 bytes, 63 characters.
        #expect(PairingCode(text: "sniffer-pair://1?s=a&n=b&k=" + String(repeating: "a", count: 62) + "%C3%A9") == nil)
        #expect(PairingCode(text: code.text.replacingOccurrences(of: "//1", with: "//2")) == nil)
    }

    private func listen(_ serve: @escaping @Sendable (LinkConnection) async -> Void) async throws -> (LinkListener, NWEndpoint.Port) {
        let listener = try LinkListener(code: code, advertises: false)
        await withCheckedContinuation { continuation in
            let once = Atomic(false)
            listener.start(state: { state in
                if state == .listening, !once.exchange(true, ordering: .relaxed) { continuation.resume() }
            }, serve: serve)
        }
        return (listener, try #require(listener.port))
    }

    @Test func messagesArriveInOrderBothWays() async throws {
        let (listener, port) = try await listen { connection in
            while let message = try? await connection.receive() { try? await connection.send(message) }
        }
        defer { listener.stop() }
        let client = LinkConnection(port: port, key: code.key)
        try await client.open()
        let big = LinkExchange(
            recording: "1", id: 7, startedAt: .now, method: "GET", url: "https://a.com", status: 200, failure: nil, duration: 0.1,
            rewrites: ["x"], touchedByAgent: true, requestHeaders: [], responseHeaders: [.init(name: "A", value: "b")],
            requestBody: Data(), requestSize: 0, responseBody: Data(repeating: 7, count: 3_000_000), responseSize: 9_000_000
        )
        for message in [LinkMessage.hello(device: "Phone", recording: nil), .exchange(big), .have(recording: "1", ids: [1, 2])] {
            try await client.send(message)
            #expect(try await client.receive() == message)
        }
        client.close()
        await #expect(throws: (any Error).self) { try await client.receive() }
    }

    @Test func aWrongKeyIsRefused() async throws {
        let served = Atomic(false)
        let (listener, port) = try await listen { _ in served.store(true, ordering: .relaxed) }
        defer { listener.stop() }
        let stranger = LinkConnection(port: port, key: Data(repeating: 1, count: 32))
        await #expect(throws: (any Error).self) { try await stranger.open(timeout: .seconds(3)) }
        let wasServed = served.load(ordering: .relaxed)
        #expect(!wasServed)
    }

    @Test func aClientWithoutAKeyIsRefused() async throws {
        let served = Atomic(false)
        let (listener, port) = try await listen { _ in served.store(true, ordering: .relaxed) }
        defer { listener.stop() }
        // Plain text instead of a handshake.
        let plain = LinkConnection(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        try await plain.open()
        try? await plain.send(.hello(device: "x", recording: nil))
        await #expect(throws: (any Error).self) { try await plain.receive() }
        let wasServed = served.load(ordering: .relaxed)
        #expect(!wasServed)
    }

    @Test func openGivesUp() async throws {
        let nobody = LinkConnection(to: PairingCode(service: "sniffer-nobody", key: code.key, macName: ""))
        await #expect(throws: (any Error).self) { try await nobody.open(timeout: .milliseconds(300)) }
    }

    @Test func cancellingRightAwayDoesNotHang() async {
        let code = code
        for delay in 0..<20 {
            let task = Task {
                let connection = LinkConnection(to: PairingCode(service: "sniffer-nobody", key: code.key, macName: ""))
                try await connection.open()
            }
            if delay > 0 { try? await Task.sleep(for: .microseconds(delay * 20)) }
            task.cancel()
            await #expect(throws: (any Error).self) { try await task.value }
        }
    }

    @Test func fingerprintIgnoresTheSwitchOnly() {
        let rule = LinkRule(folder: "F", rule: Rule(name: "R", kind: .mapLocal, pattern: "a.com/*", mapLocal: .init(status: 200)), content: Data("{}".utf8))
        var other = rule
        other.rule.enabled.toggle()
        other.rule.order = 9
        other.rule.mapLocal?.bodyFile = "x.json"
        #expect(other.fingerprint == rule.fingerprint)
        other.rule.mapLocal?.status = 500
        #expect(other.fingerprint != rule.fingerprint)
        other = rule
        other.content = Data("[]".utf8)
        #expect(other.fingerprint != rule.fingerprint)
    }
}
