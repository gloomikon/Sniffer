import Foundation
import Observation
import SnifferCore
import SnifferRules

/// Rules as the UI sees them: folders on disk, live reload, logs, and edits.
@Observable
final class RulesController {
    private(set) var folders: [RuleFolder] = []
    private(set) var loadErrors: [RuleLoadError] = []
    private(set) var logs: [RuleLogEntry] = []
    private(set) var failure: String?
    /// Called after every edit made here. The iPhone app tells its tunnel extension, which can't watch the files.
    @ObservationIgnored var onEdit: () -> Void = {}

    let store: RuleStore?
    let engine: RuleEngine?
    let interceptor: RulesInterceptor?

    private static let maxLogs = 500
    private var watchTask: Task<Void, Never>?
    private var logTask: Task<Void, Never>?

    init(root: URL) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let store = try RuleStore(root: root)
            let engine = RuleEngine(store: store)
            self.store = store
            self.engine = engine
            self.interceptor = RulesInterceptor(engine: engine, store: store)
        } catch {
            store = nil
            engine = nil
            interceptor = nil
            failure = "Can't open the rules folder: \(error)"
        }
        apply(store?.snapshot ?? .empty)
        startWatching()
    }

    private func startWatching() {
        guard let store, let engine else { return }
        watchTask = Task { [weak self] in
            for await snapshot in store.changes() {
                self?.apply(snapshot)
            }
        }
        logTask = Task { [weak self] in
            for await entry in engine.logs() {
                guard let self else { return }
                self.logs.append(entry)
                if self.logs.count > Self.maxLogs { self.logs.removeFirst(self.logs.count - Self.maxLogs) }
            }
        }
    }

    private func apply(_ snapshot: RuleSnapshot) {
        folders = snapshot.folders
        loadErrors = snapshot.loadErrors
        interceptor?.update(snapshot)
    }

    var rootURL: URL? { store?.root }

    func rule(id: String) -> Rule? {
        folders.lazy.flatMap(\.rules).first { $0.id == id }
    }

    func folder(ofRule id: String) -> RuleFolder? {
        folders.first { $0.rules.contains { $0.id == id } }
    }

    var enabledRuleCount: Int {
        folders.filter(\.enabled).reduce(0) { $0 + $1.rules.filter { $0.enabled && !$0.needsReview }.count }
    }

    /// Rules waiting for review after an import, in all folders.
    var rulesNeedingReview: Int {
        folders.reduce(0) { $0 + $1.rulesNeedingReview.count }
    }

    // MARK: Edits (errors land in `failure` for the UI)

    @discardableResult
    func createFolder(name: String) -> RuleFolder? {
        attempt { try store?.createFolder(name: name) } ?? nil
    }

    func renameFolder(_ folder: RuleFolder, to name: String) {
        var changed = folder
        changed.name = name
        attempt { try store?.updateFolder(changed) }
    }

    func setFolderEnabled(_ folder: RuleFolder, _ enabled: Bool) {
        attempt { try store?.setFolderEnabled(id: folder.id, enabled) }
    }

    func deleteFolder(_ folder: RuleFolder) {
        attempt { try store?.deleteFolder(id: folder.id) }
    }

    @discardableResult
    func createRule(_ rule: Rule, inFolder folderID: String, content: String?) -> Rule? {
        attempt { try store?.createRule(rule, inFolder: folderID, content: content.map { Data($0.utf8) }) } ?? nil
    }

    func updateRule(_ rule: Rule, content: String?) {
        attempt { _ = try store?.updateRule(rule, content: content.map { Data($0.utf8) }) }
    }

    func setRuleEnabled(_ rule: Rule, _ enabled: Bool) {
        attempt { try store?.setRuleEnabled(id: rule.id, enabled) }
    }

    func deleteRule(_ rule: Rule) {
        attempt { try store?.deleteRule(id: rule.id) }
    }

    func duplicateRule(_ rule: Rule) -> Rule? {
        attempt { try store?.duplicateRule(id: rule.id) } ?? nil
    }

    /// Moves a rule to `folderID` at `index` (end when `nil`); in the same folder it reorders.
    func moveRule(id: String, toFolder folderID: String, at index: Int?) {
        attempt { _ = try store?.moveRule(id: id, toFolder: folderID, at: index) }
    }

    func reorderRules(inFolder folderID: String, _ ids: [String]) {
        attempt { try store?.reorderRules(inFolder: folderID, ids) }
    }

    func reorderFolders(_ ids: [String]) {
        attempt { try store?.reorderFolders(ids) }
    }

    /// Moves a folder one place up (`-1`) or down (`+1`).
    func moveFolder(_ folder: RuleFolder, by offset: Int) {
        var ids = folders.map(\.id)
        guard let index = ids.firstIndex(of: folder.id), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        reorderFolders(ids)
    }

    // MARK: Sharing

    /// Writes a `.snifferrules` archive of the folder to `url`.
    func exportFolder(_ folder: RuleFolder, to url: URL) -> Bool {
        attempt {
            guard let store else { return false }
            let data = try store.exportFolder(id: folder.id)
            try data.write(to: url, options: .atomic)
            return true
        } ?? false
    }

    /// Reads and checks an archive without importing it. Large files are refused before they are read.
    nonisolated static func readArchive(at url: URL) throws -> RuleArchive.Contents {
        let limits = ZipLimits()
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= limits.maxArchiveBytes else {
            throw RuleArchive.ArchiveError.invalid("The file is \(size / 1_048_576) MB; rule archives are limited to \(limits.maxArchiveBytes / 1_048_576) MB.")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try RuleArchive.read(data, limits: limits)
    }

    /// The folder an earlier import of the same archive made, if any.
    func folderImported(from contents: RuleArchive.Contents) -> RuleFolder? {
        store?.folderImported(from: contents)
    }

    /// Adds (or, with `replacing`, updates) a folder from an archive. Its rules arrive off, awaiting review.
    @discardableResult
    func importArchive(_ contents: RuleArchive.Contents, source: String, replacing: RuleFolder? = nil) -> RuleFolder? {
        attempt { try store?.importArchive(contents, source: source, replacing: replacing?.id) } ?? nil
    }

    /// Ends the review of imported rules; turns on the ones in `enable`.
    func approveImported(_ rules: [Rule], enable: Set<String>) {
        attempt { try store?.approveImportedRules(rules.map(\.id), enable: enable) }
    }

    func content(of rule: Rule) -> String {
        store?.content(ofRule: rule.id).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func contentURL(of rule: Rule) -> URL? {
        store?.contentURL(ofRule: rule.id)
    }

    func resetState(of rule: Rule) {
        engine?.resetState(ruleID: rule.id)
    }

    func clearLogs() {
        logs.removeAll()
    }

    func testScript(_ source: String, on exchange: Exchange) async -> ScriptTestResult? {
        guard let engine else { return nil }
        return await engine.testScript(
            source: source,
            request: RulesInterceptor.ruleRequest(exchange),
            response: RulesInterceptor.ruleResponse(exchange)
        )
    }

    /// Folder for rules made from a captured request: the first one, or a new «Rules» folder.
    func defaultFolderID() -> String? {
        if let first = folders.first { return first.id }
        return createFolder(name: "Rules")?.id
    }

    private func attempt<T>(_ work: () throws -> T) -> T? {
        do {
            let result = try work()
            failure = nil
            if let store { apply(store.snapshot) }
            onEdit()
            return result
        } catch {
            failure = String(describing: error)
            return nil
        }
    }
}
