import Foundation
import Synchronization
import Testing
@testable import SnifferRules

@Suite struct MatcherHardeningTests {
    private func m(_ pattern: String, _ kind: PatternKind = .wildcard) throws -> RuleMatcher {
        try RuleMatcher(pattern: pattern, kind: kind)
    }

    @Test func defaultPortsInPatternAreIgnored() throws {
        #expect(try m("https://api.x.com:443/*").matches(method: "GET", url: "https://api.x.com/v1"))
        #expect(try m("api.x.com:443/*").matches(method: "GET", url: "https://api.x.com/v1"))
        #expect(try m("api.x.com:80/*").matches(method: "GET", url: "http://api.x.com/v1"))
        #expect(try m("http://api.x.com:80").matches(method: "GET", url: "http://api.x.com/"))
        #expect(try !m("https://api.x.com:443/*").matches(method: "GET", url: "http://api.x.com/v1"))
        #expect(try m("api.x.com:8080/*").matches(method: "GET", url: "https://api.x.com:8080/v1"))
        #expect(try !m("api.x.com:8080/*").matches(method: "GET", url: "https://api.x.com/v1"))
    }

    @Test func questionMarkIsQuerySeparatorOnlyBeforeEquals() throws {
        let p = try m("api.x.com/v?/items?id=*")
        #expect(p.matches(method: "GET", url: "https://api.x.com/v1/items?id=5"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/v1/items?other=5"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/v12/items?id=5"))
    }

    @Test func hostOnlyPatternWithQuery() throws {
        let p = try m("api.x.com?a=1")
        #expect(p.matches(method: "GET", url: "https://api.x.com/?a=1"))
        #expect(p.matches(method: "GET", url: "https://api.x.com?a=1"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/?a=2"))
        #expect(!p.matches(method: "GET", url: "https://api.x.com/"))
    }

    @Test func hostWildcardsStayInTheHost() throws {
        let p = try m("*.x.com")
        #expect(p.matches(method: "GET", url: "https://cdn.x.com/"))
        #expect(!p.matches(method: "GET", url: "https://evil.com/a.x.com"))
        #expect(!p.matches(method: "GET", url: "https://evil.com/?a.x.com"))
        #expect(try !m("*.x.com/*").matches(method: "GET", url: "https://evil.com/a.x.com/b"))
        #expect(try !m("api.?.com/*").matches(method: "GET", url: "https://api/.com/x"))
        #expect(try m("https://*").matches(method: "GET", url: "https://a.org/x?y=1"))
        #expect(try !m("https://*").matches(method: "GET", url: "http://a.org/x"))
        #expect(try m("api.x.com*").matches(method: "GET", url: "https://api.x.com/anything"))
    }

    @Test func nestedQuantifiersAreRejected() throws {
        for bad in ["(a+)+", #"(\w+/)*"#, "((ab)*c)+", "(x*){2,}", "(?:a+)*$"] {
            #expect(throws: RuleMatcher.MatcherError.self, "\(bad)") { try m(bad, .regex) }
        }
        for good in [#"(\d+\.){3}\d+"#, "(a|b)*", "(?:abc)+", "[(]+", #"\(a+\)+"#, "(a+)?", "^https://x\\.com/(v1|v2)/.*$"] {
            #expect(throws: Never.self, "\(good)") { try m(good, .regex) }
        }
        let store = try RuleStore(root: makeTempDir(), watch: false)
        let folder = try store.createFolder(name: "F")
        #expect(throws: RuleStoreError.self) {
            try store.createRule(Rule(name: "Bad", kind: .mapLocal, pattern: "(a+)+$", patternKind: .regex), inFolder: folder.id)
        }
    }

    @Test func slowRegexIsStoppedAndCountsAsNoMatch() throws {
        let p = try m("(a|a)+c", .regex)
        let url = "https://x.org/" + String(repeating: "a", count: 40)
        let start = ContinuousClock.now
        #expect(p.evaluate(method: "GET", url: url) == .timedOut)
        #expect(!p.matches(method: "GET", url: url))
        #expect(ContinuousClock.now - start < .milliseconds(500))
    }

    @Test func slowWildcardIsStopped() throws {
        let p = try m("x.com/*a*a*a*a*a*a*a*a*a*a*b")
        let url = "https://x.com/" + String(repeating: "a", count: 20_000)
        let start = ContinuousClock.now
        #expect(p.evaluate(method: "GET", url: url) != .match)
        #expect(ContinuousClock.now - start < .milliseconds(500))
    }

    @Test func longURLsAreCapped() throws {
        let p = try m("x.com/*")
        let url = "https://x.com/" + String(repeating: "é", count: 100_000)
        #expect(p.matches(method: "GET", url: url))
    }
}

@Suite struct StoreHardeningTests {
    @Test func contentFileNamesAreRestricted() throws {
        let f = try Fixture()
        func mapLocal(_ body: String) -> Rule {
            Rule(name: "M", kind: .mapLocal, pattern: "*", mapLocal: MapLocalConfig(bodyFile: body))
        }
        for bad in ["run.sh", "x", "other.rule.json", "OTHER.RULE.JSON", "folder.json", "sub/folder.json", "manifest.json", "MANIFEST.JSON", "sub/manifest.json", ".hidden.json", "sub/.git/x.json", "a/../b.json"] {
            #expect(throws: RuleStoreError.self, "\(bad)") { try f.store.createRule(mapLocal(bad), inFolder: f.folder.id) }
        }
        for good in ["a.json", "img/b.PNG", "c.bin", "d.yml"] {
            #expect(throws: Never.self, "\(good)") { try f.store.createRule(mapLocal(good), inFolder: f.folder.id) }
        }
        let script = Rule(name: "S", kind: .script, pattern: "*", script: ScriptConfig(file: "s.txt"))
        #expect(throws: RuleStoreError.self) { try f.store.createRule(script, inFolder: f.folder.id) }
    }

    @Test func statusAndHeadersAreChecked() throws {
        let f = try Fixture()
        for status in [100, 199, 600, 999] {
            #expect(throws: RuleStoreError.self) { try f.addMapLocal(pattern: "*", status: status) }
        }
        #expect(throws: RuleStoreError.self) {
            try f.addMapLocal(pattern: "*", headers: [RuleHeader(name: "X-A", value: "1\r\nSet-Cookie: a=b")])
        }
        #expect(throws: RuleStoreError.self) { try f.addMapLocal(pattern: "*", headers: [RuleHeader(name: "Bad Name", value: "1")]) }
        #expect(throws: Never.self) { try f.addMapLocal(pattern: "*", status: 599, headers: [RuleHeader(name: "X-A", value: "1")]) }
    }

    @Test func generatedBodyFileNamesUseAllowedExtensions() throws {
        let f = try Fixture()
        let text = try f.addMapLocal(name: "Text", pattern: "*", body: "hello")
        #expect(text.mapLocal?.bodyFile == "text.body.txt")
        let binary = try f.store.createRule(
            Rule(name: "Bin", kind: .mapLocal, pattern: "*", mapLocal: MapLocalConfig()),
            inFolder: f.folder.id,
            content: Data([0xFF, 0xFE, 0x00])
        )
        #expect(binary.mapLocal?.bodyFile == "bin.body.bin")
    }

    @Test func concurrentTogglesDoNotLoseEdits() async throws {
        let f = try Fixture()
        let rule = try f.addMapLocal(pattern: "a.com/*", body: "x")
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask { try? f.store.setRuleEnabled(id: rule.id, i % 2 == 0) }
                group.addTask { try? f.store.setContent(Data("v\(i)".utf8), ofRule: rule.id) }
            }
        }
        var renamed = try #require(f.store.snapshot.rule(id: rule.id))
        renamed.name = "Renamed"
        try f.store.updateRule(renamed)
        try f.store.setRuleEnabled(id: rule.id, true)
        #expect(f.store.snapshot.rule(id: rule.id)?.name == "Renamed")
        #expect(f.store.snapshot.rule(id: rule.id)?.enabled == true)
    }
}

@Suite struct BodyFileTests {
    @Test func symlinkSwappedInAfterLoadingIsRefused() async throws {
        let f = try Fixture()
        let rule = try f.addMapLocal(pattern: "a.com/*", body: "ok")
        let url = try #require(f.store.contentURL(ofRule: rule.id))
        let secret = makeTempDir().appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: secret)
        // No reload: the snapshot still points at the (now symlinked) file.
        guard case .respond(let res, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("respond"); return }
        #expect(res.body.isEmpty)
        #expect(f.logs.errors.contains { $0.message.contains("symbolic link") })
    }

    @Test func readerChecksSizeFolderAndCachesByModification() throws {
        let dir = makeTempDir()
        let reader = BodyFileReader()
        let file = dir.appendingPathComponent("a.json")
        try Data("one".utf8).write(to: file)
        #expect(try reader.read(file, inside: dir).get() == Data("one".utf8))
        try Data("second".utf8).write(to: file)
        #expect(try reader.read(file, inside: dir).get() == Data("second".utf8))

        let other = makeTempDir()
        #expect(throws: BodyFileReader.Failure.outsideFolder) { try reader.read(file, inside: other).get() }

        let big = dir.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(BodyFileReader.maxSize + 1))
        try handle.close()
        #expect(throws: BodyFileReader.Failure.tooLarge(Int64(BodyFileReader.maxSize + 1))) { try reader.read(big, inside: dir).get() }

        let fifo = dir.appendingPathComponent("pipe.json")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(throws: BodyFileReader.Failure.notRegularFile) { try reader.read(fifo, inside: dir).get() }
    }
}

@Suite struct ScriptHardeningTests {
    @Test func invalidStatusAndHeadersFromScripts() async throws {
        let f = try Fixture()
        try f.addScript(#"""
        function onRequest(req) {
          if (req.path === "/status") return { status: 99 };
          req.headers["x-good"] = "1";
          req.headers["x-split"] = "a\r\nSet-Cookie: evil=1";
          req.headers["bad name"] = "1";
        }
        """#, name: "Headers")
        let req = get("https://a.com/status")
        #expect(await f.engine.handleRequest(req) == .forward(req, responseHooks: [], applied: []))
        #expect(f.logs.errors.contains { $0.message.contains("invalid response status") })

        guard case .forward(let out, _, _) = await f.engine.handleRequest(get("https://a.com/h")) else { Issue.record("forward"); return }
        #expect(out.header("x-good") == "1")
        #expect(out.header("x-split") == nil)
        #expect(out.header("bad name") == nil)
        #expect(f.logs.all.contains { $0.level == .warning && $0.message.contains("dropped 2 invalid header") })
    }

    @Test func consoleOutputIsLimited() async throws {
        let f = try Fixture()
        try f.addScript(#"""
        function onRequest(req) {
          console.log("x".repeat(20000));
          for (let i = 0; i < 100; i++) console.log("line " + i);
        }
        """#, name: "Chatty")
        _ = await f.engine.handleRequest(get("https://a.com/x"))
        let lines = f.logs.all.filter { $0.ruleName == "Chatty" }
        #expect(lines.count == ScriptHost.maxLogsPerCall + 1)
        #expect(lines[0].message.utf8.count < ScriptHost.maxLogMessageBytes + 100)
        #expect(lines[0].message.contains("truncated"))
        #expect(lines.last?.level == .warning)
        // The budget is per call.
        _ = await f.engine.handleRequest(get("https://a.com/x"))
        #expect(f.logs.all.filter { $0.ruleName == "Chatty" }.count == 2 * (ScriptHost.maxLogsPerCall + 1))
    }

    @Test func oversizedStateIsNotSaved() async throws {
        let f = try Fixture()
        try f.addScript(#"""
        function onRequest(req, ctx) {
          ctx.state.n = (ctx.state.n || 0) + 1;
          if (req.path === "/big") ctx.state.big = "x".repeat(2 * 1024 * 1024);
          req.headers["x-n"] = String(ctx.state.n) + ":" + (ctx.state.big ? "big" : "small");
        }
        """#)
        _ = await f.engine.handleRequest(get("https://a.com/x"))
        _ = await f.engine.handleRequest(get("https://a.com/big"))
        #expect(f.logs.errors.contains { $0.message.contains("state not saved") })
        guard case .forward(let out, _, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("forward"); return }
        #expect(out.header("x-n") == "2:small")
    }

    @Test func circuitBreakerSwitchesOffARunawayRuleUntilItChanges() async throws {
        let f = try Fixture(timeLimit: 0.1)
        let rule = try f.addScript("function onRequest(req) { while (true) {} }", name: "Runaway")
        for _ in 0..<RuleEngine.breakerThreshold { _ = await f.engine.handleRequest(get("https://a.com/x")) }
        #expect(f.logs.errors.contains { $0.message.contains("switched off") })
        let timeouts = f.logs.errors.filter { $0.message.contains("timed out after") }.count
        let start = ContinuousClock.now
        _ = await f.engine.handleRequest(get("https://a.com/x"))
        #expect(ContinuousClock.now - start < .milliseconds(80))
        #expect(f.logs.errors.filter { $0.message.contains("timed out after") }.count == timeouts)

        try f.store.setContent(Data(#"function onRequest(req) { req.headers["x-ok"] = "1"; }"#.utf8), ofRule: rule.id)
        guard case .forward(let out, _, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("forward"); return }
        #expect(out.header("x-ok") == "1")
    }

    @Test func tooManyPendingCallsAreRefused() async throws {
        let f = try Fixture()
        try f.addScript("function onRequest(req) { const t = Date.now(); while (Date.now() - t < 100) {} }", name: "Busy")
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<14 {
                group.addTask { _ = await f.engine.handleRequest(get("https://a.com/x")) }
            }
        }
        #expect(f.logs.errors.contains { $0.message.contains("Too many calls waiting") })
        #expect(!f.logs.errors.contains { $0.message.contains("timed out") })
    }

    @Test func cancelledQueuedCallIsSkipped() async throws {
        let f = try Fixture()
        try f.addScript("""
        function onRequest(req, ctx) {
          ctx.state.n = (ctx.state.n || 0) + 1;
          req.headers["x-n"] = String(ctx.state.n);
          if (req.path === "/slow") { const t = Date.now(); while (Date.now() - t < 300) {} }
        }
        """)
        _ = await f.engine.handleRequest(get("https://a.com/warm")) // n = 1, hooks loaded
        let slow = Task { await f.engine.handleRequest(get("https://a.com/slow")) } // n = 2
        try await Task.sleep(for: .milliseconds(60))
        let cancelled = Task { await f.engine.handleRequest(get("https://a.com/cancelled")) }
        try await Task.sleep(for: .milliseconds(30))
        cancelled.cancel()
        let skipped = await cancelled.value
        #expect(skipped == .forward(get("https://a.com/cancelled"), responseHooks: [], applied: []))
        _ = await slow.value
        guard case .forward(let out, _, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("forward"); return }
        #expect(out.header("x-n") == "3")
        #expect(f.logs.errors.isEmpty)
    }

    @Test func scriptsDoNotRunWithoutTimeLimit() async throws {
        let root = makeTempDir()
        let store = try RuleStore(root: root, watch: false)
        let logs = LogCollector()
        let engine = RuleEngine(snapshotProvider: { store.snapshot }, scriptsAllowed: false, onLog: logs.callback())
        let folder = try store.createFolder(name: "F")
        try store.createRule(Rule(name: "S", kind: .script, pattern: "*"), inFolder: folder.id,
                             content: Data(#"function onRequest(req) { req.headers["x"] = "1"; }"#.utf8))
        let req = get("https://a.com/x")
        #expect(await engine.handleRequest(req) == .forward(req, responseHooks: [], applied: []))
        #expect(await engine.handleRequest(req) == .forward(req, responseHooks: [], applied: []))
        #expect(logs.errors.filter { $0.message.contains("Scripts are disabled") }.count == 1)
        let test = await engine.testScript(source: "function onRequest(req) {}", request: req, response: nil)
        #expect(test.error?.contains("Scripts are disabled") == true)
    }

    @Test func bigBodiesSkipScripts() async throws {
        let f = try Fixture()
        let rule = try f.addScript("""
        function onRequest(req) { req.headers["x"] = "1"; }
        function onResponse(req, res) { res.status = 201; }
        """, pattern: "a.com/*")
        let engine = RuleEngine(store: f.store, maxScriptBody: 10, onLog: f.logs.callback())
        let small = RuleRequest(method: "POST", url: "https://a.com/x", body: Data(count: 10))
        guard case .forward(let changed, let hooks, _) = await engine.handleRequest(small) else { Issue.record("forward"); return }
        #expect(changed.header("x") == "1")
        #expect(hooks == [rule.id])
        #expect(await engine.handleResponse(small, RuleResponse(status: 200, body: Data(count: 10)), hooks: hooks).0.status == 201)
        #expect(await engine.handleResponse(small, RuleResponse(status: 200, body: Data(count: 11)), hooks: hooks).0.status == 200)
        let big = RuleRequest(method: "POST", url: "https://a.com/x", body: Data(count: 11))
        #expect(await engine.handleRequest(big) == .forward(big, responseHooks: [], applied: []))
    }

    @Test func bodyCacheStaysWithinItsLimit() async throws {
        let f = try Fixture()
        try f.addMapLocal(pattern: "a.com/*", body: "longer than the cache")
        let engine = RuleEngine(store: f.store, bodyCache: 4)
        for _ in 0..<2 {
            guard case .respond(let response, _) = await engine.handleRequest(get("https://a.com/x")) else { Issue.record("respond"); return }
            #expect(String(decoding: response.body, as: UTF8.self) == "longer than the cache")
        }
    }

    @Test func stateOfDisabledRulesIsKept() async throws {
        let f = try Fixture()
        let counter = try f.addScript("""
        function onRequest(req, ctx) { ctx.state.n = (ctx.state.n || 0) + 1; req.headers["x-n"] = String(ctx.state.n); }
        """, name: "Counter", pattern: "a.com/*")
        _ = await f.engine.handleRequest(get("https://a.com/x"))
        try f.store.setRuleEnabled(id: counter.id, false)
        try f.addScript("function onRequest(req) {}", name: "Other", pattern: "b.com/*")
        _ = await f.engine.handleRequest(get("https://b.com/x")) // creates a host and prunes
        try f.store.setRuleEnabled(id: counter.id, true)
        guard case .forward(let out, _, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("forward"); return }
        #expect(out.header("x-n") == "2")
    }

    @Test func stateSurvivesRenameAndReset() async throws {
        let f = try Fixture()
        var rule = try f.addScript("""
        function onRequest(req, ctx) { ctx.state.n = (ctx.state.n || 0) + 1; req.headers["x-n"] = String(ctx.state.n); }
        """, name: "Before")
        _ = await f.engine.handleRequest(get("https://a.com/x"))
        rule.name = "After" // new context, same state
        try f.store.updateRule(rule)
        guard case .forward(let out, _, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("forward"); return }
        #expect(out.header("x-n") == "2")
        f.engine.resetState(ruleID: rule.id)
        guard case .forward(let fresh, _, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("forward"); return }
        #expect(fresh.header("x-n") == "1")
    }

    @Test func resetDuringARunningCallWins() async throws {
        let f = try Fixture()
        let rule = try f.addScript("""
        function onRequest(req, ctx) {
          ctx.state.n = (ctx.state.n || 0) + 1;
          req.headers["x-n"] = String(ctx.state.n);
          if (req.path === "/slow") { const t = Date.now(); while (Date.now() - t < 300) {} }
        }
        """)
        _ = await f.engine.handleRequest(get("https://a.com/x")) // n = 1
        let slow = Task { await f.engine.handleRequest(get("https://a.com/slow")) } // would save n = 2
        try await Task.sleep(for: .milliseconds(100))
        f.engine.resetState(ruleID: rule.id)
        _ = await slow.value
        guard case .forward(let out, _, _) = await f.engine.handleRequest(get("https://a.com/x")) else { Issue.record("forward"); return }
        #expect(out.header("x-n") == "1")
    }

    @Test func slowPatternIsLoggedOnce() async throws {
        let f = try Fixture()
        try f.store.createRule(
            Rule(name: "Slow regex", kind: .mapLocal, pattern: "(a|a)+c", patternKind: .regex, mapLocal: MapLocalConfig()),
            inFolder: f.folder.id
        )
        let url = "https://x.org/" + String(repeating: "a", count: 40)
        for _ in 0..<3 {
            #expect(await f.engine.handleRequest(get(url)) == .forward(get(url), responseHooks: [], applied: []))
        }
        #expect(f.logs.errors.filter { $0.message.contains("longer than 50 ms") }.count == 1)
    }
}
