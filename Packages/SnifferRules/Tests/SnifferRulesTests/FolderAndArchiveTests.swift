import Foundation
import Testing
@testable import SnifferRules

@Suite struct FolderOperationTests {
    @Test func reordersFoldersAndRules() throws {
        let f = try Fixture()
        let second = try f.store.createFolder(name: "Second")
        let a = try f.addMapLocal(name: "A", pattern: "a.com/*", body: "a")
        let b = try f.addMapLocal(name: "B", pattern: "b.com/*", body: "b")
        let c = try f.addMapLocal(name: "C", pattern: "c.com/*", body: "c")

        try f.store.reorderFolders([second.id, f.folder.id])
        #expect(f.store.folders.map(\.id) == [second.id, f.folder.id])

        try f.store.reorderRules(inFolder: f.folder.id, [c.id, a.id, b.id])
        #expect(f.store.snapshot.folder(id: f.folder.id)?.rules.map(\.name) == ["C", "A", "B"])
        // Survives a reload from disk.
        let reopened = try RuleStore(root: f.root, watch: false)
        #expect(reopened.snapshot.folder(id: f.folder.id)?.rules.map(\.name) == ["C", "A", "B"])
        #expect(reopened.folders.map(\.id) == [second.id, f.folder.id])
    }

    @Test func movesARuleWithItsFileToAnotherFolder() throws {
        let f = try Fixture()
        let other = try f.store.createFolder(name: "Other")
        let x = try f.addMapLocal(name: "X", pattern: "x.com/*", folderID: other.id)
        let rule = try f.addMapLocal(name: "Mock", pattern: "api.com/*", body: "{\"a\":1}")
        let oldURL = try #require(f.store.contentURL(ofRule: rule.id))

        try f.store.moveRule(id: rule.id, toFolder: other.id, at: 0)
        let snap = f.store.snapshot
        #expect(snap.folder(id: f.folder.id)?.rules.isEmpty == true)
        #expect(snap.folder(id: other.id)?.rules.map(\.id) == [rule.id, x.id])
        #expect(String(decoding: try #require(f.store.content(ofRule: rule.id)), as: UTF8.self) == "{\"a\":1}")
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(f.store.contentURL(ofRule: rule.id)?.deletingLastPathComponent().standardizedFileURL
            == f.store.directoryURL(ofFolder: other.id)?.standardizedFileURL)
        #expect(f.store.loadErrors.isEmpty)
    }

    @Test func moveWithinAFolderOnlyReorders() throws {
        let f = try Fixture()
        let a = try f.addMapLocal(name: "A", pattern: "a.com/*")
        let b = try f.addMapLocal(name: "B", pattern: "b.com/*")
        try f.store.moveRule(id: b.id, toFolder: f.folder.id, at: 0)
        #expect(f.store.snapshot.folder(id: f.folder.id)?.rules.map(\.id) == [b.id, a.id])
        // Drop-index semantics: the index counts the dragged rule's old slot.
        let c = try f.addMapLocal(name: "C", pattern: "c.com/*")
        try f.store.moveRule(id: b.id, toFolder: f.folder.id, at: 2) // [B,A,C] → between A and C
        #expect(f.store.snapshot.folder(id: f.folder.id)?.rules.map(\.id) == [a.id, b.id, c.id])
    }

    @Test func movingAScriptKeepsItsSource() throws {
        let f = try Fixture()
        let other = try f.store.createFolder(name: "Other")
        let rule = try f.addScript("function onRequest(req) { req.headers['x'] = '1' }")
        try f.store.moveRule(id: rule.id, toFolder: other.id)
        #expect(String(decoding: try #require(f.store.content(ofRule: rule.id)), as: UTF8.self).contains("req.headers['x']"))
    }

    @Test func disabledFolderTurnsOffItsRules() async throws {
        let f = try Fixture()
        try f.addMapLocal(pattern: "api.com/*", status: 201, body: "x")
        if case .respond(let r, _) = await f.engine.handleRequest(get("https://api.com/a")) {
            #expect(r.status == 201)
        } else {
            Issue.record("expected a local answer")
        }
        try f.store.setFolderEnabled(id: f.folder.id, false)
        guard case .forward = await f.engine.handleRequest(get("https://api.com/a")) else {
            Issue.record("folder off should disable its rules")
            return
        }
    }

    @Test func duplicatesARuleRightAfterIt() throws {
        let f = try Fixture()
        let a = try f.addMapLocal(name: "A", pattern: "a.com/*", body: "body")
        let b = try f.addMapLocal(name: "B", pattern: "b.com/*")
        let copy = try f.store.duplicateRule(id: a.id)
        #expect(copy.name == "A copy")
        #expect(copy.enabled == false)
        #expect(f.store.snapshot.folder(id: f.folder.id)?.rules.map(\.id) == [a.id, copy.id, b.id])
        #expect(f.store.content(ofRule: copy.id) == Data("body".utf8))
        #expect(f.store.contentURL(ofRule: copy.id) != f.store.contentURL(ofRule: a.id))
    }
}

@Suite struct ArchiveTests {
    private func populated() throws -> Fixture {
        let f = try Fixture()
        try f.store.updateFolder(RuleFolder(id: f.folder.id, name: "MyApp — paywall", enabled: true, order: 0))
        try f.addMapLocal(name: "Premium", pattern: "api.example.com/v1/subscription", status: 200,
                          headers: [RuleHeader(name: "Content-Type", value: "application/json")], body: "{\"premium\":true}")
        try f.addScript("function onResponse(req, res) { res.status = 401 }", name: "2FA", pattern: "api.example.com/v1/profile", method: "PATCH")
        try f.store.createRule(Rule(name: "Local backend", kind: .mapRemote, pattern: "api.example.com/v2/*",
                                    mapRemote: MapRemoteConfig(destination: "http://localhost:3000")), inFolder: f.folder.id)
        try f.store.createRule(Rule(name: "No ads", enabled: false, kind: .block, pattern: "ads.example.com/*",
                                    block: BlockConfig(action: .drop)), inFolder: f.folder.id)
        return f
    }

    @Test func exportImportRoundTrip() async throws {
        let f = try populated()
        let data = try f.store.exportFolder(id: f.folder.id)

        let other = try Fixture()
        let contents = try RuleArchive.read(data)
        #expect(contents.folderName == "MyApp — paywall")
        #expect(contents.rules.map(\.rule.name) == ["Premium", "2FA", "Local backend", "No ads"])
        #expect(contents.rules[1].content?.contains("res.status = 401") == true)
        #expect(contents.unusedFiles.isEmpty)

        let folder = try other.store.importArchive(contents, source: "MyApp.snifferrules")
        #expect(folder.name == "MyApp — paywall")
        #expect(folder.imported?.sourceFolderID == f.folder.id)
        #expect(folder.rules.count == 4)
        #expect(folder.rules.allSatisfy { !$0.enabled && $0.needsReview })
        #expect(folder.rules.map { $0.imported?.enabledInArchive } == [true, true, true, false])
        // Fresh IDs.
        #expect(Set(folder.rules.map(\.id)).isDisjoint(with: Set(f.store.folders.flatMap(\.rules).map(\.id))))
        #expect(other.store.content(ofRule: folder.rules[0].id) == Data("{\"premium\":true}".utf8))
        #expect(folder.rules[2].mapRemote?.destination == "http://localhost:3000")
        #expect(folder.rules[3].block?.action == .drop)
        #expect(other.store.loadErrors.isEmpty)

        // Nothing runs until reviewed.
        guard case .forward = await other.engine.handleRequest(get("https://api.example.com/v1/subscription")) else {
            Issue.record("imported rules must not run before review")
            return
        }
        // Even if something flips `enabled` behind the review's back.
        try other.store.setRuleEnabled(id: folder.rules[0].id, true)
        guard case .forward = await other.engine.handleRequest(get("https://api.example.com/v1/subscription")) else {
            Issue.record("imported rules must not run before review, even when enabled")
            return
        }

        try other.store.approveImportedRules(folder.rules.map(\.id), enable: [folder.rules[0].id])
        let approved = try #require(other.store.snapshot.folder(id: folder.id))
        #expect(approved.rules.allSatisfy { !$0.needsReview })
        #expect(approved.rules.map(\.enabled) == [true, false, false, false])
        if case .respond(let r, let applied) = await other.engine.handleRequest(get("https://api.example.com/v1/subscription")) {
            #expect(r.text == "{\"premium\":true}")
            #expect(applied == ["Premium"])
        } else {
            Issue.record("approved rule should answer")
        }
    }

    @Test func nameCollisionGetsANumber() throws {
        let f = try populated()
        let data = try f.store.exportFolder(id: f.folder.id)
        let contents = try RuleArchive.read(data)
        let first = try f.store.importArchive(contents, source: "a.snifferrules")
        let second = try f.store.importArchive(contents, source: "a.snifferrules")
        #expect(first.name == "MyApp — paywall 2")
        #expect(second.name == "MyApp — paywall 3")
        #expect(f.store.loadErrors.isEmpty)
    }

    @Test func reimportReplacesTheEarlierImport() throws {
        let f = try populated()
        let other = try Fixture()
        let first = try other.store.importArchive(try RuleArchive.read(try f.store.exportFolder(id: f.folder.id)), source: "v1.snifferrules")
        try other.store.reorderFolders([first.id, other.folder.id])

        try f.addMapLocal(name: "Added later", pattern: "api.example.com/v1/new", body: "new")
        let update = try RuleArchive.read(try f.store.exportFolder(id: f.folder.id))
        #expect(other.store.folderImported(from: update)?.id == first.id)
        let replaced = try other.store.importArchive(update, source: "v2.snifferrules", replacing: first.id)
        #expect(other.store.folders.count == 2)
        #expect(other.store.folders.first?.id == replaced.id) // keeps its place
        #expect(replaced.rules.count == 5)
        #expect(replaced.imported?.source == "v2.snifferrules")
        #expect(other.store.snapshot.folder(id: first.id) == nil)
    }

    @Test func archiveCanNotReplaceTheOwnersOwnFolder() throws {
        let f = try populated()
        // The archive carries the owner's own folder ID (e.g. sent back by a colleague).
        let contents = try RuleArchive.read(try f.store.exportFolder(id: f.folder.id))
        #expect(f.store.folderImported(from: contents) == nil)
        #expect(throws: RuleStoreError.self) { try f.store.importArchive(contents, source: "x", replacing: f.folder.id) }
        #expect(f.store.snapshot.folder(id: f.folder.id)?.rules.count == 4)
    }

    @Test func importedRulesBelongToTheOwner() throws {
        // An archive's "agent" mark would let the receiver's MCP agent edit and toggle the rule: it is dropped.
        let f = try Fixture()
        try f.store.createRule(Rule(name: "Agent", kind: .script, pattern: "*", createdBy: .agent), inFolder: f.folder.id, content: Data("//".utf8))
        let other = try Fixture()
        let folder = try other.store.importArchive(try RuleArchive.read(try f.store.exportFolder(id: f.folder.id)), source: "a")
        #expect(folder.rules.first?.createdBy == .user)
        #expect(other.store.snapshot.folders.first { $0.id == folder.id }?.rules.first?.createdBy == .user)
    }

    @Test func exportHoldsOnlyReferencedFiles() throws {
        let f = try populated()
        let dir = try #require(f.store.directoryURL(ofFolder: f.folder.id))
        try Data("secret notes".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        let entries = try ZipArchive.read(try f.store.exportFolder(id: f.folder.id))
        #expect(!entries.contains { $0.path == "notes.txt" })
        #expect(entries.contains { $0.path == "manifest.json" })
        #expect(entries.contains { $0.path == "folder.json" })
        #expect(entries.filter { $0.path.hasSuffix(".rule.json") }.count == 4)
    }

    @Test func archiveOpensWithSystemTools() throws {
        let f = try populated()
        let data = try f.store.exportFolder(id: f.folder.id)
        let dir = makeTempDir()
        let zip = dir.appendingPathComponent("a.snifferrules")
        try data.write(to: zip)
        let out = dir.appendingPathComponent("out")
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, out.path])
        let names = try FileManager.default.contentsOfDirectory(atPath: out.path)
        #expect(names.contains("manifest.json"))
        #expect(names.contains { $0.hasSuffix(".js") })
    }

    @Test func readsArchivesZippedBySystemTools() throws {
        // A colleague may unzip, edit and re-zip with Finder / ditto (data descriptors, deflate).
        let f = try populated()
        let dir = makeTempDir()
        let src = dir.appendingPathComponent("src")
        let zip = dir.appendingPathComponent("rezipped.snifferrules")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for entry in try ZipArchive.read(try f.store.exportFolder(id: f.folder.id)) {
            try entry.data.write(to: src.appendingPathComponent(entry.path))
        }
        try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", src.path, zip.path])
        let contents = try RuleArchive.read(try Data(contentsOf: zip))
        #expect(contents.rules.count == 4)
    }

    // MARK: Malicious archives

    private func archive(_ extra: [ZipArchive.Entry], manifest: Bool = true) throws -> Data {
        var entries: [ZipArchive.Entry] = []
        if manifest {
            entries.append(ZipArchive.Entry(path: "manifest.json", data: Data(#"{"format":"sniffer-rules","version":1,"exportedAt":"2026-12-06T10:00:00Z","folderID":"F","folderName":"X","ruleCount":1}"#.utf8)))
            entries.append(ZipArchive.Entry(path: "folder.json", data: Data(#"{"id":"F","name":"X"}"#.utf8)))
        }
        return try ZipArchive.write(entries + extra)
    }

    private func rejects(_ data: Data, _ fragment: String, sourceLocation: SourceLocation = #_sourceLocation) {
        do {
            _ = try RuleArchive.read(data)
            Issue.record("archive should be rejected", sourceLocation: sourceLocation)
        } catch {
            #expect(String(describing: error).localizedCaseInsensitiveContains(fragment), "\(error)", sourceLocation: sourceLocation)
        }
    }

    @Test func rejectsManifestAsContentFile() throws {
        let rule = #"{"id":"R","kind":"mapLocal","pattern":"*","mapLocal":{"status":200,"bodyFile":"manifest.json"}}"#
        rejects(try archive([ZipArchive.Entry(path: "r.rule.json", data: Data(rule.utf8))]), "manifest")
    }

    @Test func rejectsPathTraversal() throws {
        rejects(try archive([ZipArchive.Entry(path: "../evil.js", data: Data("x".utf8))]), "unsafe path")
        rejects(try archive([ZipArchive.Entry(path: "a/../../evil.js", data: Data("x".utf8))]), "unsafe path")
        rejects(try archive([ZipArchive.Entry(path: "a\\..\\evil.js", data: Data("x".utf8))]), "unsafe path")
    }

    @Test func rejectsAbsolutePaths() throws {
        rejects(try archive([ZipArchive.Entry(path: "/etc/evil", data: Data("x".utf8))]), "unsafe path")
        rejects(try archive([ZipArchive.Entry(path: "~/evil", data: Data("x".utf8))]), "unsafe path")
        rejects(try archive([ZipArchive.Entry(path: "C:/evil", data: Data("x".utf8))]), "unsafe path")
    }

    @Test func rejectsSymlinks() throws {
        var data = try archive([ZipArchive.Entry(path: "link.js", data: Data("/etc/passwd".utf8))])
        // Flip the last central-directory entry's Unix mode to a symlink (0o120777).
        let bytes = [UInt8](data)
        var offset: Int?
        for i in stride(from: bytes.count - 4, through: 0, by: -1) where bytes[i..<(i + 4)] == [0x50, 0x4B, 0x01, 0x02] {
            offset = i
            break
        }
        let entry = try #require(offset)
        let mode = UInt32(0o120777) << 16
        for k in 0..<4 { data[entry + 38 + k] = UInt8((mode >> UInt32(8 * k)) & 0xFF) }
        rejects(data, "symbolic link")
    }

    @Test func rejectsRuleContentOutsideTheFolder() throws {
        let rule = #"{"id":"r","kind":"script","pattern":"*","script":{"file":"../x.js"}}"#
        rejects(try archive([ZipArchive.Entry(path: "r.rule.json", data: Data(rule.utf8))]), "inside the folder")
        let hidden = #"{"id":"r","kind":"mapLocal","pattern":"*","mapLocal":{"bodyFile":".ssh/id"}}"#
        rejects(try archive([ZipArchive.Entry(path: "r.rule.json", data: Data(hidden.utf8))]), "hidden")
    }

    @Test func rejectsOversizedContents() throws {
        let big = Data(repeating: 0x41, count: 2 * 1024 * 1024) // deflates to almost nothing
        let data = try archive([ZipArchive.Entry(path: "big.txt", data: big)])
        #expect(data.count < 100_000)
        do {
            _ = try RuleArchive.read(data, limits: ZipLimits(maxTotalBytes: 1024 * 1024))
            Issue.record("should reject")
        } catch {
            #expect(String(describing: error).contains("too large"))
        }
        // Too many files.
        let many = (0..<20).map { ZipArchive.Entry(path: "f\($0).txt", data: Data()) }
        #expect(throws: (any Error).self) { try RuleArchive.read(try archive(many), limits: ZipLimits(maxEntries: 10)) }
        // The archive itself.
        #expect(throws: (any Error).self) { try RuleArchive.read(Data(count: 2048), limits: ZipLimits(maxArchiveBytes: 1024)) }
    }

    @Test func rejectsHeadersThatLieAboutSize() throws {
        var data = try archive([ZipArchive.Entry(path: "big.txt", data: Data(repeating: 0x41, count: 100_000))])
        let bytes = [UInt8](data)
        var offset: Int?
        for i in stride(from: bytes.count - 4, through: 0, by: -1) where bytes[i..<(i + 4)] == [0x50, 0x4B, 0x01, 0x02] {
            offset = i
            break
        }
        let entry = try #require(offset)
        // Declared uncompressed size: 10 bytes. Inflating must stop and fail, not trust it.
        for (k, b) in [UInt8(10), 0, 0, 0].enumerated() { data[entry + 24 + k] = b }
        rejects(data, "damaged")
    }

    @Test func rejectsNonArchivesAndUnknownFormats() throws {
        rejects(Data("hello".utf8), "not a ZIP")
        rejects(try archive([], manifest: false), "not a Sniffer rules archive")
        let newer = ZipArchive.Entry(path: "manifest.json", data: Data(#"{"format":"sniffer-rules","version":99,"exportedAt":"2026-12-06T10:00:00Z","folderID":"F","folderName":"X","ruleCount":0}"#.utf8))
        rejects(try ZipArchive.write([newer, ZipArchive.Entry(path: "folder.json", data: Data(#"{"id":"F","name":"X"}"#.utf8))]), "newer Sniffer")
        let unknownKind = #"{"id":"r","kind":"breakpoint","pattern":"*"}"#
        rejects(try archive([ZipArchive.Entry(path: "r.rule.json", data: Data(unknownKind.utf8))]), "kind")
        let missingFile = #"{"id":"r","kind":"script","pattern":"*","script":{"file":"x.js"}}"#
        rejects(try archive([ZipArchive.Entry(path: "r.rule.json", data: Data(missingFile.utf8))]), "not in the archive")
    }

    @Test func rejectsBadMapRemoteDestinations() throws {
        let rule = #"{"id":"r","kind":"mapRemote","pattern":"*","mapRemote":{"destination":"file:///etc/passwd"}}"#
        rejects(try archive([ZipArchive.Entry(path: "r.rule.json", data: Data(rule.utf8))]), "http or https")
    }

    @Test func failedImportLeavesNothingBehind() throws {
        let f = try Fixture()
        let before = try FileManager.default.contentsOfDirectory(atPath: f.root.path)
        var contents = try RuleArchive.read(try archive([
            ZipArchive.Entry(path: "r.rule.json", data: Data(#"{"id":"r","kind":"mapLocal","pattern":"*","mapLocal":{"bodyFile":"b.json"}}"#.utf8)),
            ZipArchive.Entry(path: "b.json", data: Data("{}".utf8)),
        ]))
        // Tamper after validation: the store validates again and must clean up.
        contents.rules[0].rule.mapLocal?.bodyFile = "../../escape.json"
        #expect(throws: (any Error).self) { try f.store.importArchive(contents, source: "x") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).sorted() == before.sorted())
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }
}

@Suite struct NewRuleKindTests {
    @Test func mapRemoteRewritesHostKeepsPathAndQuery() async throws {
        let f = try Fixture()
        try f.store.createRule(Rule(name: "To local", kind: .mapRemote, pattern: "api.example.com/*",
                                    mapRemote: MapRemoteConfig(destination: "http://localhost:3000")), inFolder: f.folder.id)
        let outcome = await f.engine.handleRequest(get("https://api.example.com/v1/me?a=1&b=2", headers: [RuleHeader(name: "Host", value: "api.example.com")]))
        guard case .forward(let request, _, let applied) = outcome else {
            Issue.record("expected forward")
            return
        }
        #expect(request.url == "http://localhost:3000/v1/me?a=1&b=2")
        #expect(request.header("Host") == "localhost:3000")
        #expect(request.headers.filter { $0.name.lowercased() == "host" }.count == 1)
        #expect(applied == ["To local"])
    }

    @Test func mapRemoteComponents() throws {
        let req = get("https://api.x.com:8443/v1/users?id=7")
        func map(_ destination: String, path: Bool = true, query: Bool = true) throws -> String {
            try MapRemote.apply(MapRemoteConfig(destination: destination, preservePath: path, preserveQuery: query), to: req).url
        }
        #expect(try map("https://staging.x.com") == "https://staging.x.com/v1/users?id=7")
        #expect(try map("staging.x.com") == "https://staging.x.com/v1/users?id=7")        // scheme kept, port reset (new host)
        #expect(try map("https://api.x.com") == "https://api.x.com:8443/v1/users?id=7")   // same server keeps its port
        #expect(try map("http://127.0.0.1:8080/api") == "http://127.0.0.1:8080/api/v1/users?id=7")
        #expect(try map("http://127.0.0.1:8080/api/", path: false) == "http://127.0.0.1:8080/api?id=7")
        #expect(try map("http://127.0.0.1:8080", path: false, query: false) == "http://127.0.0.1:8080/")
        #expect(try map("http://127.0.0.1:8080/x?debug=1") == "http://127.0.0.1:8080/x/v1/users?debug=1&id=7")
        #expect(try map("http://127.0.0.1:8080/x?debug=1", query: false) == "http://127.0.0.1:8080/x/v1/users?debug=1")
        #expect(try map("http://[::1]:3000") == "http://[::1]:3000/v1/users?id=7")
        #expect(try map("https://dev.x.com:443") == "https://dev.x.com/v1/users?id=7")
        #expect(try map("localhost:3000/cb?next=http://x", path: false, query: false) == "https://localhost:3000/cb?next=http://x")
        #expect(throws: MapRemote.Failure.self) { try map("ftp://x.com") }
        #expect(throws: MapRemote.Failure.self) { try map("") }
        #expect(throws: MapRemote.Failure.self) { try map("http://user:pw@x.com") }
    }

    @Test func mapRemoteAppliesAfterScriptsAndMatchesTheClientURL() async throws {
        let f = try Fixture()
        try f.addScript("function onRequest(req) { req.headers['X-Debug'] = '1' }", pattern: "api.x.com/*")
        try f.store.createRule(Rule(name: "Remote", kind: .mapRemote, pattern: "api.x.com/*",
                                    mapRemote: MapRemoteConfig(destination: "http://localhost:3000")), inFolder: f.folder.id)
        try f.store.createRule(Rule(name: "Second remote", kind: .mapRemote, pattern: "*",
                                    mapRemote: MapRemoteConfig(destination: "http://localhost:4000")), inFolder: f.folder.id)
        guard case .forward(let request, _, let applied) = await f.engine.handleRequest(get("https://api.x.com/a")) else {
            Issue.record("expected forward")
            return
        }
        #expect(request.url == "http://localhost:3000/a")
        #expect(request.header("X-Debug") == "1")
        #expect(applied == ["Script", "Remote"]) // only the first Map Remote
    }

    @Test func mapLocalWinsOverMapRemote() async throws {
        let f = try Fixture()
        try f.store.createRule(Rule(name: "Remote", kind: .mapRemote, pattern: "api.x.com/*",
                                    mapRemote: MapRemoteConfig(destination: "http://localhost:3000")), inFolder: f.folder.id)
        try f.addMapLocal(name: "Local", pattern: "api.x.com/me", body: "me")
        guard case .respond(let r, let applied) = await f.engine.handleRequest(get("https://api.x.com/me")) else {
            Issue.record("expected local answer")
            return
        }
        #expect(r.text == "me")
        #expect(applied == ["Local"])
    }

    @Test func blockAnswers403ByDefault() async throws {
        let f = try Fixture()
        try f.store.createRule(Rule(name: "No analytics", kind: .block, pattern: "*.analytics.com/*"), inFolder: f.folder.id)
        try f.addMapLocal(name: "Local", pattern: "*", body: "x")
        guard case .respond(let r, let applied) = await f.engine.handleRequest(get("https://t.analytics.com/collect")) else {
            Issue.record("expected a block answer")
            return
        }
        #expect(r.status == 403)
        #expect(r.text.contains("No analytics"))
        #expect(applied == ["No analytics"])
        // Other URLs are not blocked.
        if case .respond(let other, _) = await f.engine.handleRequest(get("https://api.x.com/")) {
            #expect(other.text == "x")
        }
    }

    @Test func blockCanUseAnotherStatusOrDrop() async throws {
        let f = try Fixture()
        let rule = try f.store.createRule(Rule(name: "Gone", kind: .block, pattern: "a.com/*", block: BlockConfig(action: .respond, status: 410)), inFolder: f.folder.id)
        if case .respond(let r, _) = await f.engine.handleRequest(get("https://a.com/x")) {
            #expect(r.status == 410)
        } else {
            Issue.record("expected 410")
        }
        var drop = rule
        drop.block = BlockConfig(action: .drop)
        try f.store.updateRule(drop)
        guard case .drop(let applied) = await f.engine.handleRequest(get("https://a.com/x")) else {
            Issue.record("expected drop")
            return
        }
        #expect(applied == ["Gone"])
    }

    @Test func blockRespectsMethod() async throws {
        let f = try Fixture()
        try f.store.createRule(Rule(name: "No deletes", kind: .block, method: "DELETE", pattern: "api.x.com/*"), inFolder: f.folder.id)
        guard case .forward = await f.engine.handleRequest(get("https://api.x.com/item/1")) else {
            Issue.record("GET must pass")
            return
        }
        guard case .respond = await f.engine.handleRequest(get("https://api.x.com/item/1", method: "DELETE")) else {
            Issue.record("DELETE must be blocked")
            return
        }
    }

    @Test func storeRejectsInvalidNewKinds() throws {
        let f = try Fixture()
        #expect(throws: RuleStoreError.self) {
            try f.store.createRule(Rule(name: "x", kind: .mapRemote, pattern: "*", mapRemote: MapRemoteConfig(destination: "javascript:alert(1)")), inFolder: f.folder.id)
        }
        #expect(throws: RuleStoreError.self) {
            try f.store.createRule(Rule(name: "x", kind: .mapRemote, pattern: "*"), inFolder: f.folder.id)
        }
        #expect(throws: RuleStoreError.self) {
            try f.store.createRule(Rule(name: "x", kind: .block, pattern: "*", block: BlockConfig(action: .respond, status: 99)), inFolder: f.folder.id)
        }
    }

    @Test func handWrittenNewKindsLoad() throws {
        let root = makeTempDir()
        let dir = root.appendingPathComponent("f")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"id":"F","name":"F"}"#.utf8).write(to: dir.appendingPathComponent("folder.json"))
        try Data(#"{"id":"a","kind":"block","pattern":"ads.com/*","enabled":true}"#.utf8).write(to: dir.appendingPathComponent("a.rule.json"))
        try Data(#"{"id":"b","kind":"mapRemote","pattern":"x.com/*","enabled":true,"mapRemote":{"destination":"localhost:3000"}}"#.utf8).write(to: dir.appendingPathComponent("b.rule.json"))
        let store = try RuleStore(root: root, watch: false)
        #expect(store.loadErrors.isEmpty)
        #expect(store.snapshot.active.count == 2)
        #expect(store.snapshot.rule(id: "b")?.mapRemote?.preservePath == true)
    }
}
