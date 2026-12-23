import Foundation
import SnifferRules
import Testing
@testable import SnifferLink

/// The Mac's copy and the phone's store, with the messages passed by hand.
private struct Pair {
    let mac: PhoneRules
    let phone: RuleStore
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "link-\(UUID().uuidString)")
        mac = try PhoneRules(directory: root.appending(path: "mac"))
        phone = try RuleStore(root: root.appending(path: "phone"), watch: false)
    }

    func sync(mayEnable: Bool = false) {
        mac.received(phone.agentRules())
        let (done, refused) = AgentEdits.apply(mac.edits(), to: phone, mayEnable: mayEnable)
        mac.finished(done: done, refused: refused)
        mac.received(phone.agentRules())
    }

    func make(_ body: String = "{}", enabled: Bool = false) throws -> String {
        try mac.change { store in
            try store.createRule(
                Rule(name: "Mock", enabled: enabled, kind: .mapLocal, pattern: "a.com/*", createdBy: .agent, mapLocal: .init(status: 200)),
                inFolder: store.snapshot.folders.first?.id ?? store.createFolder(name: "App").id, content: Data(body.utf8)
            ).id
        }
    }

    /// The agent changes the content.
    func write(_ body: String, _ id: String) throws {
        try mac.change { try $0.setContent(Data(body.utf8), ofRule: id); return id }
    }

    /// Delivers the edits; the phone's rules don't come back yet.
    func deliver(mayEnable: Bool = false, answerArrives: Bool = true) {
        let (done, refused) = AgentEdits.apply(mac.edits(), to: phone, mayEnable: mayEnable)
        if answerArrives { mac.finished(done: done, refused: refused) }
    }

    func phoneBody(_ id: String) -> String? { phone.content(ofRule: id).map { String(decoding: $0, as: UTF8.self) } }
}

@Suite struct RuleSyncTests {
    @Test func aNewRuleArrivesSwitchedOff() throws {
        let pair = try Pair()
        let id = try pair.make(enabled: true)
        #expect(pair.mac.isWaiting(id))
        pair.sync()
        #expect(pair.phoneBody(id) == "{}")
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == false)
        #expect(!pair.mac.isWaiting(id))
        #expect(pair.mac.store.snapshot.rule(id: id)?.enabled == false)
        #expect(pair.phone.snapshot.folders.map(\.name) == ["App"])
    }

    @Test func theOwnerMayLetAgentsTurnRulesOn() throws {
        let pair = try Pair()
        let id = try pair.make(enabled: true)
        pair.sync(mayEnable: true)
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == true)
    }

    @Test func anEditSwitchesTheRuleOffAndKeepsOneCopy() throws {
        let pair = try Pair()
        let id = try pair.make()
        pair.sync()
        try pair.phone.setRuleEnabled(id: id, true)
        pair.sync()
        #expect(pair.mac.store.snapshot.rule(id: id)?.enabled == true)
        try pair.write("[1]", id)
        pair.sync()
        #expect(pair.phoneBody(id) == "[1]")
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == false)
        #expect(pair.phone.agentRules().count == 1)
    }

    @Test func theOwnersChangeWins() throws {
        let pair = try Pair()
        let id = try pair.make()
        pair.sync()
        try pair.write("agent", id)
        try pair.phone.setContent(Data("owner".utf8), ofRule: id)
        pair.sync()
        #expect(pair.phoneBody(id) == "owner")
        #expect(pair.mac.refusal(id) != nil)
        #expect(pair.mac.store.content(ofRule: id) == Data("owner".utf8))
    }

    @Test func deletionsGoBothWays() throws {
        let pair = try Pair()
        let first = try pair.make(), second = try pair.make()
        pair.sync()
        try pair.mac.change { try $0.deleteRule(id: first); return first }
        try pair.phone.deleteRule(id: second)
        pair.sync()
        #expect(pair.phone.agentRules().isEmpty)
        #expect(pair.mac.store.agentRules().isEmpty)
        #expect(pair.mac.waitingCount == 0)
    }

    @Test func aRuleTheOwnerDeletedDoesNotComeBack() throws {
        let pair = try Pair()
        let id = try pair.make()
        pair.sync()
        try pair.phone.deleteRule(id: id)
        try pair.write("x", id)
        pair.sync()
        #expect(pair.phone.agentRules().isEmpty)
        #expect(pair.mac.store.agentRules().isEmpty)
    }

    @Test func ownerRulesAreOutOfReach() throws {
        let pair = try Pair()
        let folder = try pair.phone.createFolder(name: "Mine")
        let mine = try pair.phone.createRule(Rule(name: "Mine", kind: .mapLocal, pattern: "b.com"), inFolder: folder.id, content: Data("m".utf8))
        #expect(pair.phone.agentRules().isEmpty)
        let result = AgentEdits.apply([LinkEdit(id: mine.id, change: .delete, base: nil)], to: pair.phone, mayEnable: true)
        #expect(result.done.isEmpty)
        #expect(pair.phoneBody(mine.id) == "m")
    }

    @Test func aLostAnswerIsHarmless() throws {
        let pair = try Pair()
        let id = try pair.make(enabled: true)
        _ = AgentEdits.apply(pair.mac.edits(), to: pair.phone, mayEnable: false)
        pair.sync()
        #expect(!pair.mac.isWaiting(id))
        #expect(pair.phone.agentRules().count == 1)
        #expect(pair.mac.refusal(id) == nil)
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == false)
    }

    @Test func anEditDuringDeliveryIsNotLost() throws {
        let pair = try Pair()
        let id = try pair.make("one")
        let (done, refused) = AgentEdits.apply(pair.mac.edits(), to: pair.phone, mayEnable: false)
        try pair.write("two", id)
        pair.mac.finished(done: done, refused: refused)
        #expect(pair.mac.isWaiting(id))
        pair.sync()
        #expect(pair.phoneBody(id) == "two")
        #expect(!pair.mac.isWaiting(id))
    }

    @Test func waitingEditsSurviveARestart() throws {
        let pair = try Pair()
        let id = try pair.make("kept")
        let restarted = try PhoneRules(directory: pair.root.appending(path: "mac"))
        #expect(restarted.isWaiting(id))
        restarted.received([])
        let result = AgentEdits.apply(restarted.edits(), to: pair.phone, mayEnable: false)
        #expect(result.done == [id])
        #expect(pair.phoneBody(id) == "kept")
    }

    @Test func anEditBetweenTheAnswerAndTheRulesArrives() throws {
        let pair = try Pair()
        let id = try pair.make("one")
        pair.deliver()
        try pair.write("two", id)
        pair.sync()
        #expect(pair.phoneBody(id) == "two")
        #expect(pair.mac.refusal(id) == nil)
    }

    @Test func anEditAfterALostAnswerArrives() throws {
        let pair = try Pair()
        let id = try pair.make("one")
        pair.deliver(answerArrives: false)
        try pair.write("two", id)
        pair.sync()
        #expect(pair.phoneBody(id) == "two")
        #expect(pair.mac.refusal(id) == nil)
    }

    @Test(arguments: [true, false]) func theOwnersSwitchStays(mayEnable: Bool) throws {
        let pair = try Pair()
        let id = try pair.make(enabled: true)
        pair.sync(mayEnable: true)
        // Off on the phone, still on in the Mac's copy, which the agent edits.
        try pair.phone.setRuleEnabled(id: id, false)
        try pair.write("new", id)
        pair.deliver(mayEnable: mayEnable)
        #expect(pair.phoneBody(id) == "new")
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == false)
    }

    @Test func aResentRuleDoesNotUndoTheOwnersSwitch() throws {
        let pair = try Pair()
        let id = try pair.make()
        pair.deliver(answerArrives: false)
        try pair.phone.setRuleEnabled(id: id, true)
        pair.deliver()
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == true)
    }

    @Test func anAgentMayAlwaysSwitchOff() throws {
        let pair = try Pair()
        let id = try pair.make(enabled: true)
        pair.sync(mayEnable: true)
        try pair.mac.change { try $0.setRuleEnabled(id: id, false); return id }
        pair.sync()
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == false)
        try pair.mac.change { try $0.setRuleEnabled(id: id, true); return id }
        pair.sync()
        #expect(pair.phone.snapshot.rule(id: id)?.enabled == false)
    }
}
