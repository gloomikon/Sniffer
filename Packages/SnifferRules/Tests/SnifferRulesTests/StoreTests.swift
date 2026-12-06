import Foundation
import Testing
@testable import SnifferRules

@Suite struct StoreTests {
    @Test func roundTripThroughDisk() throws {
        let f = try Fixture()
        let mock = try f.addMapLocal(
            name: "Premium user",
            pattern: "api.x.com/v1/me",
            status: 201,
            headers: [RuleHeader(name: "Content-Type", value: "application/json")],
            body: #"{"premium":true}"#
        )
        let script = try f.addScript("function onRequest(req) {}", name: "Strip auth")
        let second = try f.store.createFolder(name: "Weather — empty day", enabled: false)

        #expect(mock.mapLocal?.bodyFile == "premium-user.body.json")
        #expect(script.script?.file == "strip-auth.js")
        #expect(script.order == mock.order + 1)
        #expect(second.order == f.folder.order + 1)

        let dir = try #require(f.store.directoryURL(ofFolder: f.folder.id))
        let ruleFile = dir.appendingPathComponent("premium-user.rule.json")
        let text = try String(contentsOf: ruleFile, encoding: .utf8)
        #expect(text.contains("\"bodyFile\" : \"premium-user.body.json\""))
        #expect(text.range(of: "\"createdAt\"")!.lowerBound < text.range(of: "\"id\"")!.lowerBound) // sorted keys
        #expect(f.store.content(ofRule: mock.id) == Data(#"{"premium":true}"#.utf8))

        let reopened = try RuleStore(root: f.root, watch: false)
        #expect(reopened.folders == f.store.folders)
        #expect(reopened.loadErrors.isEmpty)
        #expect(reopened.folders.map(\.name) == ["Test folder", "Weather — empty day"])
        #expect(reopened.folders[1].enabled == false)
    }

    @Test func crudAndToggles() throws {
        let f = try Fixture()
        var rule = try f.addMapLocal(pattern: "a.com/*", body: "hi")
        rule.name = "Renamed"
        rule.mapLocal?.status = 404
        try f.store.updateRule(rule, content: Data("bye".utf8))
        #expect(f.store.snapshot.rule(id: rule.id)?.name == "Renamed")
        #expect(f.store.snapshot.rule(id: rule.id)?.mapLocal?.status == 404)
        #expect(f.store.content(ofRule: rule.id) == Data("bye".utf8))

        try f.store.setRuleEnabled(id: rule.id, false)
        #expect(f.store.snapshot.rule(id: rule.id)?.enabled == false)
        try f.store.setFolderEnabled(id: f.folder.id, false)
        #expect(f.store.snapshot.folder(id: f.folder.id)?.enabled == false)

        let bodyURL = try #require(f.store.contentURL(ofRule: rule.id))
        try f.store.deleteRule(id: rule.id)
        #expect(f.store.snapshot.rule(id: rule.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: bodyURL.path))

        try f.store.deleteFolder(id: f.folder.id)
        #expect(f.store.folders.isEmpty)
    }

    @Test func rejectsPathsOutsideTheFolder() throws {
        let f = try Fixture()
        let bad = Rule(name: "Bad", kind: .mapLocal, pattern: "*", mapLocal: MapLocalConfig(bodyFile: "../../etc/passwd"))
        #expect(throws: RuleStoreError.self) { try f.store.createRule(bad, inFolder: f.folder.id) }
        let badRegex = Rule(name: "Bad regex", kind: .mapLocal, pattern: "([", patternKind: .regex, mapLocal: MapLocalConfig())
        #expect(throws: RuleStoreError.self) { try f.store.createRule(badRegex, inFolder: f.folder.id) }
    }

    @Test func invalidFilesBecomeLoadErrors() throws {
        let f = try Fixture()
        let good = try f.addMapLocal(pattern: "a.com/*", body: "ok")
        let dir = try #require(f.store.directoryURL(ofFolder: f.folder.id))
        try Data("{ not json".utf8).write(to: dir.appendingPathComponent("broken.rule.json"))
        try Data(#"{"name":"no id","kind":"mapLocal","pattern":"*"}"#.utf8).write(to: dir.appendingPathComponent("noid.rule.json"))
        let dup = try Data(contentsOf: dir.appendingPathComponent("mock.rule.json"))
        try dup.write(to: dir.appendingPathComponent("zz-copy.rule.json"))
        try Data(#"{"id":"r1","kind":"mapLocal","pattern":"(","patternKind":"regex","mapLocal":{}}"#.utf8)
            .write(to: dir.appendingPathComponent("regex.rule.json"))
        try Data(#"{"id":"r2","kind":"script","pattern":"*","script":{"file":"../x.js"}}"#.utf8)
            .write(to: dir.appendingPathComponent("escape.rule.json"))
        try FileManager.default.createDirectory(at: f.root.appendingPathComponent("no-meta"), withIntermediateDirectories: true)
        // Hand-written headers as an object are accepted.
        try Data(#"{"id":"r3","kind":"mapLocal","pattern":"b.com","mapLocal":{"status":204,"headers":{"X-A":"1"}}}"#.utf8)
            .write(to: dir.appendingPathComponent("hand.rule.json"))

        f.store.reload()
        let errors = f.store.loadErrors.map(\.path)
        #expect(errors.contains { $0.hasSuffix("broken.rule.json") })
        #expect(errors.contains { $0.hasSuffix("noid.rule.json") })
        #expect(errors.contains { $0.hasSuffix("zz-copy.rule.json") })
        #expect(errors.contains { $0.hasSuffix("regex.rule.json") })
        #expect(errors.contains { $0.hasSuffix("escape.rule.json") })
        #expect(errors.contains { $0 == "no-meta/folder.json" })

        let snap = f.store.snapshot
        #expect(snap.rule(id: good.id) != nil)
        #expect(snap.rule(id: "r3")?.mapLocal?.headers == [RuleHeader(name: "X-A", value: "1")])
        // Invalid rules are listed (so the UI can show them) but never active.
        #expect(snap.activeByID["r1"] == nil)
        #expect(snap.activeByID["r2"] == nil)
        // A hand-written rule without "enabled" loads switched off.
        #expect(snap.rule(id: "r3")?.enabled == false)
        #expect(snap.activeByID["r3"] == nil)
    }

    @Test func watcherPicksUpHandEdit() async throws {
        let f = try Fixture(watch: true)
        let rule = try f.addMapLocal(name: "Before", pattern: "a.com/*", body: "x")
        let changes = f.store.changes()
        let file = try #require(f.store.directoryURL(ofFolder: f.folder.id)).appendingPathComponent("before.rule.json")

        // Let FSEvents deliver our own writes first; they must not count as changes.
        try await Task.sleep(for: .milliseconds(400))
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"Before\"", with: "\"After\"")
        try text.write(to: file, atomically: false, encoding: .utf8)

        let seen = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                for await snap in changes {
                    if let name = snap.rule(id: rule.id)?.name, name == "After" { return name }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(seen == "After")
        #expect(f.store.snapshot.rule(id: rule.id)?.name == "After")
        f.store.stopWatching()
    }
}
