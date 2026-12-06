import Foundation

/// `.snifferrules` archives: one folder of rules, shared between Macs.
///
/// A ZIP with a flat layout that mirrors the folder on disk:
///
/// ```
/// manifest.json            {"format": "sniffer-rules", "version": 1, "exportedAt", "folderID", "folderName", "ruleCount"}
/// folder.json              the folder's meta (id, name, enabled, order)
/// <slug>.rule.json         one per rule, same format as on disk
/// <body / script files>    only the files the rules reference
/// ```
///
/// Importing never extracts the ZIP to disk: entries are checked and read into memory
/// (`ZipArchive.read`), the rules are decoded and validated like hand-made ones, and the folder
/// is written by the store under a new directory. Imported rules are off and flagged for review;
/// nothing in the archive runs at import time.
///
/// Folders copied into the rules directory by hand (or by `git pull`) are the owner's own files
/// and load like any other folder, without a review: only archives go through it.
public enum RuleArchive {
    public static let fileExtension = "snifferrules"
    public static let uniformTypeIdentifier = "com.gloomikon.sniffer.rules"
    static let format = "sniffer-rules"
    /// Bumped when the archive gains something an older Sniffer can't read.
    public static let version = 1
    static let manifestFile = "manifest.json"

    struct Manifest: Codable {
        var format: String
        var version: Int
        var exportedAt: Date
        var folderID: String
        var folderName: String
        var ruleCount: Int
    }

    public enum ArchiveError: Error, CustomStringConvertible, Sendable, Equatable {
        case invalid(String)

        public var description: String {
            switch self {
            case .invalid(let message): message
            }
        }
    }

    /// One rule as it will be imported.
    public struct RulePreview: Sendable, Hashable, Identifiable {
        public var rule: Rule
        /// Script source or Map Local body, as text (binary bodies are summarized).
        public var content: String?
        public var contentBytes: Int
        public var id: String { rule.id }
    }

    /// What an archive holds, checked and decoded, before anything is written.
    public struct Contents: Sendable {
        public var folderName: String
        public var sourceFolderID: String
        public var exportedAt: Date
        public var rules: [RulePreview]
        /// Files in the archive that no rule uses (ignored).
        public var unusedFiles: [String]
        var files: [String: Data]

        /// Bytes of a rule's content file.
        func content(of rule: Rule) -> Data? {
            rule.contentFile.flatMap { files[$0] }
        }
    }

    // MARK: Reading

    /// Checks and decodes an archive. Throws on anything unsafe or unreadable; the whole archive is rejected.
    public static func read(_ data: Data, limits: ZipLimits = ZipLimits()) throws -> Contents {
        let entries: [ZipArchive.Entry]
        do {
            entries = try ZipArchive.read(data, limits: limits.zip)
        } catch let error as ZipArchive.ZipError {
            throw ArchiveError.invalid(error.description)
        }
        var files: [String: Data] = [:]
        for entry in entries { files[entry.path] = entry.data }

        guard let manifestData = files[manifestFile] else {
            throw ArchiveError.invalid("This is not a Sniffer rules archive (no manifest.json).")
        }
        let decoder = RuleStore.makeDecoder()
        guard let manifest = try? decoder.decode(Manifest.self, from: manifestData), manifest.format == format else {
            throw ArchiveError.invalid("This is not a Sniffer rules archive (unknown manifest).")
        }
        guard manifest.version <= version else {
            throw ArchiveError.invalid("This archive was made by a newer Sniffer (format \(manifest.version)). Update Sniffer to import it.")
        }
        guard let metaData = files[RuleStore.folderMetaFile],
              let meta = try? decoder.decode(RuleStore.FolderMeta.self, from: metaData) else {
            throw ArchiveError.invalid("The archive has no readable folder.json.")
        }
        let name = meta.name.trimmingCharacters(in: .whitespacesAndNewlines)

        var rules: [RulePreview] = []
        var used: Set<String> = [manifestFile, RuleStore.folderMetaFile]
        var ids = Set<String>()
        for path in files.keys.sorted() where path.hasSuffix(RuleStore.ruleSuffix) {
            guard !path.contains("/") else {
                throw ArchiveError.invalid("Rule files must be at the top of the archive: \(path)")
            }
            used.insert(path)
            let rule: Rule
            do {
                rule = try decoder.decode(Rule.self, from: files[path] ?? Data())
            } catch DecodingError.dataCorrupted(let context) where context.codingPath.last?.stringValue == "kind" {
                throw ArchiveError.invalid("\(path) uses a rule kind this Sniffer doesn't know. Update Sniffer to import it.")
            } catch {
                throw ArchiveError.invalid("\(path) can't be read: \(error)")
            }
            guard ids.insert(rule.id).inserted else { throw ArchiveError.invalid("Two rules share the id \(rule.id).") }
            do {
                try RuleStore.validate(rule)
            } catch {
                throw ArchiveError.invalid("\(path): \(error)")
            }
            var text: String?
            var bytes = 0
            if let file = rule.contentFile {
                guard let content = files[file] else {
                    throw ArchiveError.invalid("\(path) refers to \(file), which is not in the archive.")
                }
                used.insert(file)
                bytes = content.count
                text = String(data: content, encoding: .utf8)
            }
            rules.append(RulePreview(rule: rule, content: text, contentBytes: bytes))
        }
        rules.sort { ($0.rule.order, $0.rule.name, $0.rule.id) < ($1.rule.order, $1.rule.name, $1.rule.id) }
        return Contents(
            folderName: name.isEmpty ? "Imported rules" : name,
            sourceFolderID: meta.id,
            exportedAt: manifest.exportedAt,
            rules: rules,
            unusedFiles: files.keys.filter { !used.contains($0) }.sorted(),
            files: files
        )
    }

    // MARK: Writing

    /// The archive for one folder: its meta, every rule file and the content files they use.
    static func make(folder: RuleFolder, contents: [String: Data], date: Date = Date()) throws -> Data {
        var entries: [ZipArchive.Entry] = []
        let manifest = Manifest(format: format, version: version, exportedAt: date, folderID: folder.id,
                                folderName: folder.name, ruleCount: folder.rules.count)
        entries.append(ZipArchive.Entry(path: manifestFile, data: try encode(manifest)))
        let meta = RuleStore.FolderMeta(id: folder.id, name: folder.name, enabled: folder.enabled, order: folder.order, imported: nil)
        entries.append(ZipArchive.Entry(path: RuleStore.folderMetaFile, data: try encode(meta)))
        var usedNames = Set<String>([manifestFile.lowercased(), RuleStore.folderMetaFile.lowercased()])
        var written = Set<String>()
        for rule in folder.rules {
            var rule = rule
            rule.imported = nil
            var base = RuleStore.slug(rule.name, fallback: "rule")
            var n = 2
            while usedNames.contains((base + RuleStore.ruleSuffix).lowercased()) {
                base = "\(RuleStore.slug(rule.name, fallback: "rule"))-\(n)"
                n += 1
            }
            usedNames.insert((base + RuleStore.ruleSuffix).lowercased())
            entries.append(ZipArchive.Entry(path: base + RuleStore.ruleSuffix, data: try encode(rule)))
            if let file = rule.contentFile, !written.contains(file), let data = contents[file] {
                written.insert(file)
                usedNames.insert(file.lowercased())
                entries.append(ZipArchive.Entry(path: file, data: data))
            }
        }
        return try ZipArchive.write(entries, date: date)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        var data = try RuleStore.encoder.encode(value)
        data.append(0x0A)
        return data
    }
}

/// Size caps for reading archives.
public struct ZipLimits: Sendable {
    public var maxArchiveBytes: Int
    public var maxTotalBytes: Int
    public var maxEntries: Int

    /// 50 MB archive, 50 MB unpacked, 1000 files.
    public init(maxArchiveBytes: Int = 50 * 1024 * 1024, maxTotalBytes: Int = 50 * 1024 * 1024, maxEntries: Int = 1000) {
        self.maxArchiveBytes = maxArchiveBytes
        self.maxTotalBytes = maxTotalBytes
        self.maxEntries = maxEntries
    }

    var zip: ZipArchive.Limits {
        ZipArchive.Limits(maxArchiveBytes: maxArchiveBytes, maxTotalBytes: maxTotalBytes, maxEntries: maxEntries)
    }
}

// MARK: - Store

extension RuleStore {
    /// A `.snifferrules` archive of one folder. Rule files and the bodies and scripts they use; nothing else
    /// in the folder's directory is included.
    public func exportFolder(id: String) throws -> Data {
        let snap = snapshot
        guard let folder = snap.folder(id: id), let dir = snap.folderDirs[id] else { throw RuleStoreError.folderNotFound(id) }
        var contents: [String: Data] = [:]
        for rule in folder.rules {
            guard let file = rule.contentFile, contents[file] == nil else { continue }
            guard let url = Self.resolve(file, in: dir), let data = try? Data(contentsOf: url) else {
                throw RuleStoreError.io("\(rule.name): file \(file) is missing")
            }
            contents[file] = data
        }
        return try RuleArchive.make(folder: folder, contents: contents)
    }

    /// The folder imported from this archive before, if any (same source folder ID).
    public func folderImported(from contents: RuleArchive.Contents) -> RuleFolder? {
        // Only folders that were themselves imported: an archive must never replace one of the owner's own folders.
        snapshot.folders.first { $0.imported?.sourceFolderID == contents.sourceFolderID }
    }

    /// Adds the archive's folder. Every rule gets a new ID, is switched off and flagged for review.
    ///
    /// - Parameters:
    ///   - source: archive file name, shown in the review.
    ///   - replacing: an existing folder to replace (an update of an earlier import). The new folder takes
    ///     its place in the order; the old one and its files are removed.
    @discardableResult
    public func importArchive(_ contents: RuleArchive.Contents, source: String, replacing replacedID: String? = nil) throws -> RuleFolder {
        try ioLock.withLock { _ in
            let snap = state.withLock { $0 }
            let fm = FileManager.default
            var replacedDir: URL?
            var order = (snap.folders.map(\.order).max() ?? -1) + 1
            var name = contents.folderName
            if let replacedID {
                guard let old = snap.folder(id: replacedID), old.imported != nil, let dir = snap.folderDirs[replacedID] else {
                    throw RuleStoreError.folderNotFound(replacedID)
                }
                replacedDir = dir
                order = old.order
                name = old.name
            } else {
                name = Self.uniqueFolderName(name, existing: snap.folders.map(\.name))
            }

            // Written to a hidden staging directory (skipped by `load`), then renamed into place.
            let staging = root.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
            let folder = RuleFolder(
                name: name, enabled: true, order: order,
                imported: FolderImportInfo(source: source, sourceFolderID: contents.sourceFolderID)
            )
            do {
                try fm.createDirectory(at: staging, withIntermediateDirectories: false)
                try Self.writeFolderMeta(folder, to: staging)
                let now = Date()
                for (index, preview) in contents.rules.enumerated() {
                    var rule = preview.rule
                    rule.id = UUID().uuidString
                    rule.order = index
                    rule.enabled = false
                    // Imported rules belong to the owner, who reviews them: an "agent" mark from the archive
                    // would let the receiver's MCP agent edit or switch them. (The mark's host restriction
                    // isn't kept either: the archive's author sets it, so it can't be relied on.)
                    rule.createdBy = .user
                    rule.imported = RuleImportInfo(date: now, source: source, enabledInArchive: preview.rule.enabled)
                    try Self.validate(rule)
                    let fileName = Self.uniqueName(base: Self.slug(rule.name, fallback: "rule"), suffix: Self.ruleSuffix, in: staging)
                    try writeContent(contents.content(of: preview.rule), for: rule, in: staging)
                    try Self.writeRule(rule, to: staging.appendingPathComponent(fileName))
                }
                if let replacedDir {
                    // Old folder aside (hidden), new one in, then the old one goes; a failed move puts it back.
                    let aside = root.appendingPathComponent(".replaced-\(UUID().uuidString)", isDirectory: true)
                    try fm.moveItem(at: replacedDir, to: aside)
                    do {
                        try fm.moveItem(at: staging, to: replacedDir)
                    } catch {
                        try? fm.moveItem(at: aside, to: replacedDir)
                        throw error
                    }
                    try? fm.removeItem(at: aside)
                } else {
                    let finalName = Self.uniqueName(base: Self.slug(name, fallback: "folder"), suffix: "", in: root)
                    try fm.moveItem(at: staging, to: root.appendingPathComponent(finalName, isDirectory: true))
                }
            } catch {
                try? fm.removeItem(at: staging)
                if let error = error as? RuleStoreError { throw error }
                throw RuleStoreError.io(error.localizedDescription)
            }
            reloadLocked()
            return state.withLock { $0.folder(id: folder.id) } ?? folder
        }
    }

    /// `name`, or `name 2`, `name 3`… if a folder already has it (case-insensitive).
    static func uniqueFolderName(_ name: String, existing: [String]) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        var n = 2
        while taken.contains("\(name) \(n)".lowercased()) { n += 1 }
        return "\(name) \(n)"
    }
}
