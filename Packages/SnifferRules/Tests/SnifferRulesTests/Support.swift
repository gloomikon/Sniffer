import Foundation
import Synchronization
@testable import SnifferRules

func makeTempDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnifferRulesTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

final class LogCollector: Sendable {
    private let entries = Mutex<[RuleLogEntry]>([])

    var all: [RuleLogEntry] { entries.withLock { $0 } }
    var errors: [RuleLogEntry] { all.filter { $0.level == .error } }

    func callback() -> @Sendable (RuleLogEntry) -> Void {
        { [self] entry in entries.withLock { $0.append(entry) } }
    }
}

/// A store in a temp dir with one folder, plus an engine and a log collector.
struct Fixture {
    let root: URL
    let store: RuleStore
    let engine: RuleEngine
    let logs: LogCollector
    let folder: RuleFolder

    init(watch: Bool = false, timeLimit: Double = 1.0) throws {
        root = makeTempDir()
        store = try RuleStore(root: root, watch: watch)
        logs = LogCollector()
        engine = RuleEngine(store: store, scriptTimeLimit: timeLimit, onLog: logs.callback())
        folder = try store.createFolder(name: "Test folder")
    }

    @discardableResult
    func addScript(_ source: String, name: String = "Script", pattern: String = "*", method: String? = nil, folderID: String? = nil) throws -> Rule {
        try store.createRule(
            Rule(name: name, kind: .script, method: method, pattern: pattern),
            inFolder: folderID ?? folder.id,
            content: Data(source.utf8)
        )
    }

    @discardableResult
    func addMapLocal(name: String = "Mock", pattern: String, status: Int = 200, headers: [RuleHeader] = [], body: String? = nil, folderID: String? = nil) throws -> Rule {
        try store.createRule(
            Rule(name: name, kind: .mapLocal, pattern: pattern, mapLocal: MapLocalConfig(status: status, headers: headers)),
            inFolder: folderID ?? folder.id,
            content: body.map { Data($0.utf8) }
        )
    }
}

extension RuleRequest {
    func header(_ name: String) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }
}

extension RuleResponse {
    func header(_ name: String) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }

    var json: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    var text: String { String(decoding: body, as: UTF8.self) }
}

func get(_ url: String, method: String = "GET", headers: [RuleHeader] = [], body: String = "") -> RuleRequest {
    RuleRequest(method: method, url: url, headers: headers, body: Data(body.utf8))
}
