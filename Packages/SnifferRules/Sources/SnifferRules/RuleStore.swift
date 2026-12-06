import CoreServices
import Foundation
import Synchronization

/// An immutable view of all rules on disk at one moment.
public struct RuleSnapshot: Sendable, Equatable {
    /// All folders (enabled or not), sorted by `order`; rules inside sorted by `order`.
    public var folders: [RuleFolder]
    /// Files that could not be loaded. They are skipped, never fatal.
    public var loadErrors: [RuleLoadError]

    var folderDirs: [String: URL] = [:]
    var ruleFiles: [String: URL] = [:]
    var ruleFolderIDs: [String: String] = [:]
    var scriptSources: [String: String] = [:]
    /// Enabled rules of enabled folders whose pattern compiled, in evaluation order.
    var active: [ActiveRule] = []
    var activeByID: [String: ActiveRule] = [:]

    public static let empty = RuleSnapshot(folders: [], loadErrors: [])

    public func folder(id: String) -> RuleFolder? {
        folders.first { $0.id == id }
    }

    public func rule(id: String) -> Rule? {
        for folder in folders {
            if let rule = folder.rules.first(where: { $0.id == id }) { return rule }
        }
        return nil
    }

    public func folderID(ofRule ruleID: String) -> String? {
        ruleFolderIDs[ruleID]
    }

    public static func == (lhs: RuleSnapshot, rhs: RuleSnapshot) -> Bool {
        lhs.folders == rhs.folders
            && lhs.loadErrors == rhs.loadErrors
            && lhs.folderDirs == rhs.folderDirs
            && lhs.ruleFiles == rhs.ruleFiles
            && lhs.scriptSources == rhs.scriptSources
    }
}

/// A rule ready for evaluation.
struct ActiveRule: Sendable {
    var rule: Rule
    var folderID: String
    var folderDir: URL
    var matcher: RuleMatcher
    /// Script source; `nil` for map local or when the script file could not be read.
    var scriptSource: String?
    /// Absolute URL of the body / script file, if any.
    var contentURL: URL?
}

public enum RuleStoreError: Error, CustomStringConvertible, Sendable {
    case folderNotFound(String)
    case ruleNotFound(String)
    case invalidRule(String)
    case io(String)

    public var description: String {
        switch self {
        case .folderNotFound(let id): "Folder not found: \(id)"
        case .ruleNotFound(let id): "Rule not found: \(id)"
        case .invalidRule(let message): "Invalid rule: \(message)"
        case .io(let message): "File error: \(message)"
        }
    }
}

/// Rules stored as plain files:
///
/// ```
/// <root>/<folder-dir>/folder.json          folder meta (id, name, enabled, order)
/// <root>/<folder-dir>/<slug>.rule.json     one rule
/// <root>/<folder-dir>/<slug>.body.json     map-local body (any name, referenced by bodyFile)
/// <root>/<folder-dir>/<slug>.js            script (referenced by script.file)
/// ```
///
/// Rule files end in `.rule.json` so body files may be `.json` too. File and directory names
/// are chosen once at creation and kept when a rule or folder is renamed. All writes are atomic.
/// The directory is watched: hand edits reload the store and publish a change.
public final class RuleStore: Sendable {
    public let root: URL

    private let state: Mutex<RuleSnapshot>
    private let broadcaster = Broadcaster<RuleSnapshot>()
    private let watcher = Mutex<DirectoryWatcher?>(nil)
    /// Serializes mutations and reloads (disk + snapshot) without holding `state` during IO.
    private let ioLock = Mutex<Void>(())

    static let folderMetaFile = "folder.json"
    static let ruleSuffix = ".rule.json"

    /// - Parameters:
    ///   - root: rules directory; created if missing.
    ///   - watch: watch the directory for hand edits (FSEvents, ~200 ms debounce).
    public init(root: URL, watch: Bool = true) throws {
        self.root = root.standardizedFileURL
        do {
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        } catch {
            throw RuleStoreError.io(error.localizedDescription)
        }
        state = Mutex(Self.load(root: self.root))
        if watch { startWatching() }
    }

    deinit {
        watcher.withLock { $0?.stop() }
        broadcaster.finish()
    }

    // MARK: Reading

    public var snapshot: RuleSnapshot { state.withLock { $0 } }
    public var folders: [RuleFolder] { snapshot.folders }
    public var loadErrors: [RuleLoadError] { snapshot.loadErrors }

    /// Emits a new snapshot after every change (own mutations and hand edits). Not the current one.
    public func changes() -> AsyncStream<RuleSnapshot> {
        broadcaster.stream()
    }

    /// Re-reads everything from disk; publishes if anything changed.
    public func reload() {
        ioLock.withLock { _ in reloadLocked() }
    }

    /// Absolute URL of a rule's body or script file, e.g. to open it in the default editor.
    public func contentURL(ofRule id: String) -> URL? {
        let snap = snapshot
        guard let rule = snap.rule(id: id), let file = rule.contentFile,
              let folderID = snap.ruleFolderIDs[id], let dir = snap.folderDirs[folderID] else { return nil }
        return Self.resolve(file, in: dir)
    }

    /// Absolute URL of a folder's directory.
    public func directoryURL(ofFolder id: String) -> URL? {
        snapshot.folderDirs[id]
    }

    /// Body (map local) or source (script) bytes. `nil` if the rule has no content file or it is missing.
    public func content(ofRule id: String) -> Data? {
        guard let url = contentURL(ofRule: id) else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: Folders

    @discardableResult
    public func createFolder(name: String, enabled: Bool = true) throws -> RuleFolder {
        try ioLock.withLock { _ in
            let snap = state.withLock { $0 }
            let order = (snap.folders.map(\.order).max() ?? -1) + 1
            let dirName = Self.uniqueName(base: Self.slug(name, fallback: "folder"), suffix: "", in: root)
            let dir = root.appendingPathComponent(dirName, isDirectory: true)
            let folder = RuleFolder(name: name, enabled: enabled, order: order)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                try Self.writeFolderMeta(folder, to: dir)
            } catch let error as RuleStoreError {
                throw error
            } catch {
                throw RuleStoreError.io(error.localizedDescription)
            }
            reloadLocked()
            return state.withLock { $0.folder(id: folder.id) } ?? folder
        }
    }

    /// Saves name, enabled and order. `folder.rules` is ignored.
    public func updateFolder(_ folder: RuleFolder) throws {
        try ioLock.withLock { _ in try updateFolderLocked(folder) }
    }

    public func setFolderEnabled(id: String, _ enabled: Bool) throws {
        try ioLock.withLock { _ in
            guard var folder = state.withLock({ $0.folder(id: id) }) else { throw RuleStoreError.folderNotFound(id) }
            folder.enabled = enabled
            try updateFolderLocked(folder)
        }
    }

    /// Caller holds `ioLock`.
    private func updateFolderLocked(_ folder: RuleFolder) throws {
        guard let dir = state.withLock({ $0.folderDirs[folder.id] }) else { throw RuleStoreError.folderNotFound(folder.id) }
        try Self.writeFolderMeta(folder, to: dir)
        reloadLocked()
    }

    /// Deletes the folder directory with all its rules and files.
    public func deleteFolder(id: String) throws {
        try ioLock.withLock { _ in
            guard let dir = state.withLock({ $0.folderDirs[id] }) else { throw RuleStoreError.folderNotFound(id) }
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                throw RuleStoreError.io(error.localizedDescription)
            }
            reloadLocked()
        }
    }

    // MARK: Rules

    /// Creates a rule in a folder. `order` is set to the end of the folder.
    ///
    /// - Parameter content: map-local body or script source. When given and the rule has no
    ///   content file name yet, one is generated (`<slug>.body.<ext>` / `<slug>.js`).
    ///   A script rule without content gets a starter template.
    @discardableResult
    public func createRule(_ rule: Rule, inFolder folderID: String, content: Data? = nil) throws -> Rule {
        try ioLock.withLock { _ in
            let snap = state.withLock { $0 }
            guard let dir = snap.folderDirs[folderID], let folder = snap.folder(id: folderID) else {
                throw RuleStoreError.folderNotFound(folderID)
            }
            guard snap.rule(id: rule.id) == nil else { throw RuleStoreError.invalidRule("duplicate id \(rule.id)") }
            var rule = rule
            rule.order = (folder.rules.map(\.order).max() ?? -1) + 1
            let slug = Self.slug(rule.name, fallback: "rule")
            let fileName = Self.uniqueName(base: slug, suffix: Self.ruleSuffix, in: dir)
            let fileSlug = String(fileName.dropLast(Self.ruleSuffix.count))
            var content = content
            if rule.kind == .script, rule.script?.file.isEmpty ?? true {
                rule.script = ScriptConfig(file: Self.uniqueName(base: fileSlug, suffix: ".js", in: dir))
                if content == nil { content = Data(Self.scriptTemplate.utf8) }
            }
            if rule.kind == .mapLocal {
                if rule.mapLocal == nil { rule.mapLocal = MapLocalConfig() }
                if let content, rule.mapLocal?.bodyFile == nil {
                    let ext = Self.bodyExtension(for: rule.mapLocal?.headers ?? [], content: content)
                    rule.mapLocal?.bodyFile = Self.uniqueName(base: fileSlug, suffix: ".body\(ext)", in: dir)
                }
            }
            try Self.validate(rule)
            try writeContent(content, for: rule, in: dir)
            try Self.writeRule(rule, to: dir.appendingPathComponent(fileName))
            reloadLocked()
            return state.withLock { $0.rule(id: rule.id) } ?? rule
        }
    }

    /// Saves a rule in place (same file, same folder).
    /// - Parameter content: new body / script bytes; `nil` leaves the file as is.
    @discardableResult
    public func updateRule(_ rule: Rule, content: Data? = nil) throws -> Rule {
        try ioLock.withLock { _ in try updateRuleLocked(rule, content: content) }
    }

    public func setRuleEnabled(id: String, _ enabled: Bool) throws {
        try ioLock.withLock { _ in
            guard var rule = state.withLock({ $0.rule(id: id) }) else { throw RuleStoreError.ruleNotFound(id) }
            rule.enabled = enabled
            try updateRuleLocked(rule, content: nil)
        }
    }

    /// Caller holds `ioLock`.
    @discardableResult
    private func updateRuleLocked(_ rule: Rule, content: Data?) throws -> Rule {
        let snap = state.withLock { $0 }
        guard let file = snap.ruleFiles[rule.id], let folderID = snap.ruleFolderIDs[rule.id],
              let dir = snap.folderDirs[folderID] else { throw RuleStoreError.ruleNotFound(rule.id) }
        var rule = rule
        let fileSlug = String(file.lastPathComponent.dropLast(Self.ruleSuffix.count))
        if rule.kind == .script, rule.script?.file.isEmpty ?? true {
            rule.script = ScriptConfig(file: Self.uniqueName(base: fileSlug, suffix: ".js", in: dir))
        }
        if rule.kind == .mapLocal {
            if rule.mapLocal == nil { rule.mapLocal = MapLocalConfig() }
            if let content, rule.mapLocal?.bodyFile == nil {
                let ext = Self.bodyExtension(for: rule.mapLocal?.headers ?? [], content: content)
                rule.mapLocal?.bodyFile = Self.uniqueName(base: fileSlug, suffix: ".body\(ext)", in: dir)
            }
        }
        try Self.validate(rule)
        try writeContent(content, for: rule, in: dir)
        try Self.writeRule(rule, to: file)
        reloadLocked()
        return state.withLock { $0.rule(id: rule.id) } ?? rule
    }

    /// Deletes the rule file and its content file unless another rule in the folder uses it.
    public func deleteRule(id: String) throws {
        try ioLock.withLock { _ in
            let snap = state.withLock { $0 }
            guard let file = snap.ruleFiles[id], let folderID = snap.ruleFolderIDs[id],
                  let dir = snap.folderDirs[folderID], let folder = snap.folder(id: folderID),
                  let rule = snap.rule(id: id) else { throw RuleStoreError.ruleNotFound(id) }
            do {
                try FileManager.default.removeItem(at: file)
                if let content = rule.contentFile,
                   !folder.rules.contains(where: { $0.id != id && $0.contentFile == content }),
                   let url = Self.resolve(content, in: dir),
                   FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                throw RuleStoreError.io(error.localizedDescription)
            }
            reloadLocked()
        }
    }

    /// Replaces a rule's body (map local) or source (script). Creates the file name if needed.
    public func setContent(_ data: Data, ofRule id: String) throws {
        try ioLock.withLock { _ in
            guard let rule = state.withLock({ $0.rule(id: id) }) else { throw RuleStoreError.ruleNotFound(id) }
            try updateRuleLocked(rule, content: data)
        }
    }

    // MARK: Watching

    public func stopWatching() {
        watcher.withLock {
            $0?.stop()
            $0 = nil
        }
    }

    private func startWatching() {
        let w = DirectoryWatcher(path: root.path) { [weak self] in
            self?.reload()
        }
        watcher.withLock { $0 = w }
        w.start()
    }

    // MARK: Internals

    /// Caller holds `ioLock`.
    private func reloadLocked() {
        let fresh = Self.load(root: root)
        let changed = state.withLock { current -> Bool in
            guard current != fresh else { return false }
            current = fresh
            return true
        }
        if changed { broadcaster.yield(fresh) }
    }

    private func writeContent(_ content: Data?, for rule: Rule, in dir: URL) throws {
        guard let content, let file = rule.contentFile else { return }
        guard let url = Self.resolve(file, in: dir) else {
            throw RuleStoreError.invalidRule("content file must stay inside the folder: \(file)")
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, options: .atomic)
        } catch {
            throw RuleStoreError.io(error.localizedDescription)
        }
    }

    static func validate(_ rule: Rule) throws {
        do {
            _ = try RuleMatcher(rule: rule)
        } catch {
            throw RuleStoreError.invalidRule("\(error)")
        }
        switch rule.kind {
        case .mapLocal:
            guard let config = rule.mapLocal else { throw RuleStoreError.invalidRule("mapLocal settings missing") }
            guard HTTPHeaderCheck.allowedStatus.contains(config.status) else {
                throw RuleStoreError.invalidRule("status \(config.status) out of range (200-599)")
            }
            for header in config.headers {
                guard HTTPHeaderCheck.isValidName(header.name) else {
                    throw RuleStoreError.invalidRule("header name is not a valid HTTP token: \(header.name.debugDescription)")
                }
                guard HTTPHeaderCheck.isValidValue(header.value) else {
                    throw RuleStoreError.invalidRule("header \(header.name) contains CR, LF or NUL")
                }
            }
            if let body = config.bodyFile {
                try checkContentFile(body, field: "bodyFile", allowed: bodyFileExtensions)
            }
        case .script:
            guard let file = rule.script?.file, !file.isEmpty else { throw RuleStoreError.invalidRule("script file missing") }
            try checkContentFile(file, field: "script file", allowed: ["js"])
        }
    }

    /// Extensions a Map Local body file may have: text and media only.
    static let bodyFileExtensions: Set<String> = [
        "json", "js", "txt", "html", "htm", "xml", "csv", "plist", "yaml", "yml",
        "png", "jpg", "jpeg", "gif", "webp", "svg", "pdf", "mp4", "mp3", "bin",
    ]

    /// A content file must be a plain relative path inside the folder, with no hidden component,
    /// not a rule or folder file, and with an allowed extension.
    private static func checkContentFile(_ path: String, field: String, allowed: Set<String>) throws {
        guard isSafeRelativePath(path) else {
            throw RuleStoreError.invalidRule("\(field) must be a relative path inside the folder: \(path)")
        }
        let components = path.split(separator: "/")
        guard !components.contains(where: { $0.hasPrefix(".") }) else {
            throw RuleStoreError.invalidRule("\(field) must not contain hidden names (starting with \".\"): \(path)")
        }
        let lower = path.lowercased()
        guard !lower.hasSuffix(ruleSuffix), components.last.map({ $0.lowercased() }) != folderMetaFile else {
            throw RuleStoreError.invalidRule("\(field) must not point to a rule or folder file: \(path)")
        }
        let ext = (lower as NSString).pathExtension
        guard allowed.contains(ext) else {
            let list = allowed.sorted().map { "." + $0 }.joined(separator: " ")
            throw RuleStoreError.invalidRule("\(field) must end in one of \(list): \(path)")
        }
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        return !path.split(separator: "/").contains("..")
    }

    /// Resolves a folder-relative path; `nil` if it escapes the folder (symlinks included).
    static func resolve(_ relative: String, in dir: URL) -> URL? {
        guard isSafeRelativePath(relative) else { return nil }
        let url = dir.appendingPathComponent(relative).standardizedFileURL
        let base = dir.resolvingSymlinksInPath().path
        guard realPath(of: url).hasPrefix(base + "/") else { return nil }
        return url
    }

    /// Symlink-resolved path, also for files that do not exist yet (resolves the deepest existing ancestor).
    private static func realPath(of url: URL) -> String {
        var existing = url
        var rest: [String] = []
        let fm = FileManager.default
        while !fm.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in rest { resolved.appendPathComponent(component) }
        return resolved.path
    }

    // MARK: Encoding

    private struct FolderMeta: Codable {
        var id: String
        var name: String
        var enabled: Bool?
        var order: Int?
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func writeFolderMeta(_ folder: RuleFolder, to dir: URL) throws {
        let meta = FolderMeta(id: folder.id, name: folder.name, enabled: folder.enabled, order: folder.order)
        do {
            var data = try encoder.encode(meta)
            data.append(0x0A)
            try data.write(to: dir.appendingPathComponent(folderMetaFile), options: .atomic)
        } catch {
            throw RuleStoreError.io(error.localizedDescription)
        }
    }

    private static func writeRule(_ rule: Rule, to url: URL) throws {
        do {
            var data = try encoder.encode(rule)
            data.append(0x0A)
            try data.write(to: url, options: .atomic)
        } catch {
            throw RuleStoreError.io(error.localizedDescription)
        }
    }

    // MARK: Loading

    static func load(root: URL) -> RuleSnapshot {
        let fm = FileManager.default
        var snap = RuleSnapshot.empty
        var errors: [RuleLoadError] = []
        let decoder = makeDecoder()
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var seenRuleIDs = Set<String>()

        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let dirName = dir.lastPathComponent
            let metaURL = dir.appendingPathComponent(folderMetaFile)
            guard let metaData = try? Data(contentsOf: metaURL) else {
                errors.append(RuleLoadError(path: "\(dirName)/\(folderMetaFile)", message: "Missing folder.json"))
                continue
            }
            let meta: FolderMeta
            do {
                meta = try decoder.decode(FolderMeta.self, from: metaData)
            } catch {
                errors.append(RuleLoadError(path: "\(dirName)/\(folderMetaFile)", message: describe(error)))
                continue
            }
            if snap.folderDirs[meta.id] != nil {
                errors.append(RuleLoadError(path: "\(dirName)/\(folderMetaFile)", message: "Duplicate folder id \(meta.id)"))
                continue
            }
            var folder = RuleFolder(id: meta.id, name: meta.name, enabled: meta.enabled ?? true, order: meta.order ?? 0)
            snap.folderDirs[meta.id] = dir

            let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            for file in files.sorted() where file.hasSuffix(ruleSuffix) && !file.hasPrefix(".") {
                let path = "\(dirName)/\(file)"
                let url = dir.appendingPathComponent(file)
                let rule: Rule
                do {
                    rule = try decoder.decode(Rule.self, from: Data(contentsOf: url))
                } catch {
                    errors.append(RuleLoadError(path: path, message: describe(error)))
                    continue
                }
                guard !seenRuleIDs.contains(rule.id) else {
                    errors.append(RuleLoadError(path: path, message: "Duplicate rule id \(rule.id)"))
                    continue
                }
                seenRuleIDs.insert(rule.id)
                folder.rules.append(rule)
                snap.ruleFiles[rule.id] = url
                snap.ruleFolderIDs[rule.id] = meta.id

                if rule.kind == .script, let file = rule.script?.file, let scriptURL = resolve(file, in: dir) {
                    if let data = try? Data(contentsOf: scriptURL) {
                        snap.scriptSources[rule.id] = String(decoding: data, as: UTF8.self)
                    } else {
                        errors.append(RuleLoadError(path: "\(dirName)/\(file)", message: "Script file missing (rule \(rule.name))"))
                    }
                }
            }
            folder.rules.sort { ($0.order, $0.name, $0.id) < ($1.order, $1.name, $1.id) }
            snap.folders.append(folder)
        }
        snap.folders.sort { ($0.order, $0.name, $0.id) < ($1.order, $1.name, $1.id) }

        // Evaluation order.
        for folder in snap.folders where folder.enabled {
            guard let dir = snap.folderDirs[folder.id] else { continue }
            let dirName = dir.lastPathComponent
            for rule in folder.rules {
                let path = snap.ruleFiles[rule.id].map { "\(dirName)/\($0.lastPathComponent)" } ?? dirName
                do {
                    try validate(rule)
                } catch {
                    errors.append(RuleLoadError(path: path, message: "\(error)"))
                    continue
                }
                guard rule.enabled, let matcher = try? RuleMatcher(rule: rule) else { continue }
                let active = ActiveRule(
                    rule: rule,
                    folderID: folder.id,
                    folderDir: dir,
                    matcher: matcher,
                    scriptSource: snap.scriptSources[rule.id],
                    contentURL: rule.contentFile.flatMap { resolve($0, in: dir) }
                )
                snap.active.append(active)
                snap.activeByID[rule.id] = active
            }
        }
        snap.loadErrors = errors
        return snap
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case DecodingError.dataCorrupted(let ctx):
            return "Invalid JSON: \(ctx.debugDescription)"
        case DecodingError.keyNotFound(let key, _):
            return "Missing field \"\(key.stringValue)\""
        case DecodingError.typeMismatch(_, let ctx), DecodingError.valueNotFound(_, let ctx):
            let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
            return "Wrong value at \"\(path)\": \(ctx.debugDescription)"
        default:
            return error.localizedDescription
        }
    }

    // MARK: Names

    static func slug(_ name: String, fallback: String) -> String {
        var out = ""
        var lastDash = false
        for scalar in name.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                out.unicodeScalars.append(scalar)
                lastDash = false
            } else if !lastDash, !out.isEmpty {
                out += "-"
                lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 60 { out = String(out.prefix(60)) }
        return out.isEmpty ? fallback : out
    }

    static func uniqueName(base: String, suffix: String, in dir: URL) -> String {
        let fm = FileManager.default
        var candidate = base + suffix
        var n = 2
        while fm.fileExists(atPath: dir.appendingPathComponent(candidate).path) {
            candidate = "\(base)-\(n)\(suffix)"
            n += 1
        }
        return candidate
    }

    /// Extension for a new body file, from the content type; unknown types get `.txt` for UTF-8
    /// text and `.bin` otherwise. Always one of `bodyFileExtensions`.
    static func bodyExtension(for headers: [RuleHeader], content: Data) -> String {
        let type = headers.first { $0.name.lowercased() == "content-type" }?.value.lowercased() ?? ""
        if type.contains("json") { return ".json" }
        if type.contains("svg") { return ".svg" }
        if type.contains("html") { return ".html" }
        if type.contains("xml") { return ".xml" }
        if type.contains("javascript") { return ".js" }
        if type.contains("csv") { return ".csv" }
        if type.contains("yaml") { return ".yaml" }
        if type.contains("png") { return ".png" }
        if type.contains("jpeg") { return ".jpg" }
        if type.contains("gif") { return ".gif" }
        if type.contains("webp") { return ".webp" }
        if type.contains("pdf") { return ".pdf" }
        if type.contains("mp4") { return ".mp4" }
        if type.contains("mpeg") { return ".mp3" }
        if type.hasPrefix("text/") { return ".txt" }
        return String(data: content, encoding: .utf8) != nil ? ".txt" : ".bin"
    }

    static let scriptTemplate = """
    // Sniffer script rule. See SCRIPTING.md for the full API.

    function onRequest(req, ctx) {
      // Change req in place and return nothing to forward it,
      // or return { status, headers, json | body } to answer without the server.
    }

    function onResponse(req, res, ctx) {
      // Change res in place, or return a new response object.
    }

    """
}

// MARK: - FSEvents

/// Watches a directory tree with FSEvents and calls `onChange` (debounced by the stream latency).
private final class DirectoryWatcher: @unchecked Sendable {
    private let path: String
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "SnifferRules.watcher")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var stream: FSEventStreamRef?

    init(path: String, onChange: @escaping @Sendable () -> Void) {
        self.path = path
        self.onChange = onChange
        queue.setSpecific(key: queueKey, value: true)
    }

    func start() {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags
        ) else { return }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    /// Must be called before the watcher is released (the stream holds an unretained pointer).
    func stop() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        // Drain callbacks already queued for this watcher (unless we are one of them).
        if DispatchQueue.getSpecific(key: queueKey) != true {
            queue.sync {}
        }
    }
}
