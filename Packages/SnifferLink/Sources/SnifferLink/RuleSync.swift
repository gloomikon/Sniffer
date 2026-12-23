import Foundation
import SnifferRules
import Synchronization

extension RuleStore {
    /// The rules agents made, with their content.
    public func agentRules() -> [LinkRule] {
        snapshot.folders.flatMap { folder in
            folder.rules.filter { $0.createdBy == .agent && !$0.needsReview }.map {
                LinkRule(folder: folder.name, rule: $0, content: content(ofRule: $0.id) ?? Data())
            }
        }
    }

    func agentRule(id: String) -> LinkRule? { agentRules().first { $0.rule.id == id } }

    /// Stores a rule from the other side under its own id. File names are this store's business.
    func upsert(_ link: LinkRule) throws {
        let snapshot = snapshot
        let folderID = try snapshot.folders.first { $0.name.caseInsensitiveCompare(link.folder) == .orderedSame }?.id
            ?? createFolder(name: link.folder).id
        var rule = link.rule
        rule.createdBy = .agent
        guard let old = snapshot.rule(id: rule.id) else {
            rule.mapLocal?.bodyFile = nil
            rule.script = nil
            try createRule(rule, inFolder: folderID, content: link.content)
            return
        }
        if snapshot.folderID(ofRule: rule.id) != folderID { try moveRule(id: rule.id, toFolder: folderID) }
        let stored = self.snapshot.rule(id: rule.id) ?? old
        rule.order = stored.order
        rule.mapLocal?.bodyFile = stored.mapLocal?.bodyFile
        rule.script = stored.script
        try updateRule(rule, content: link.content)
    }
}

/// The Mac's copy of the agent-made rewrites on the phone. Agents edit it any time; the edits wait here until the
/// phone's app connects. The phone decides: what it sends replaces everything here that has no waiting edit.
public final class PhoneRules: Sendable {
    public let store: RuleStore

    private struct Waiting: Codable {
        var isDelete: Bool
        /// The phone's version the first of these edits started from.
        var base: LinkVersion?
    }

    private struct State {
        var waiting: [String: Waiting] = [:]
        /// The versions on the phone.
        var onPhone: [String: LinkVersion] = [:]
        /// What went out last, nil for a deletion: tells whether the agent edited again meanwhile.
        var sent: [String: LinkVersion?] = [:]
        var refused: [String: String] = [:]
    }

    private let state: Mutex<State>
    /// Held while `store` and `state` change together: a message from the phone must not undo an edit in between.
    private let changing = NSLock()
    private let waitingFile: URL

    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        store = try RuleStore(root: directory.appending(path: "Rules"), watch: false)
        waitingFile = directory.appending(path: "waiting.json")
        var initial = State()
        if let data = try? Data(contentsOf: waitingFile), let saved = try? JSONDecoder().decode([String: Waiting].self, from: data) {
            initial.waiting = saved
        }
        let waiting = initial.waiting
        initial.onPhone = Dictionary(uniqueKeysWithValues: store.agentRules().map { ($0.rule.id, LinkVersion($0)) })
            .filter { waiting[$0.key] == nil }
        state = Mutex(initial)
    }

    // MARK: Agent

    /// Every agent edit goes through here. `body` creates, changes, switches or deletes one rule and returns its id.
    @discardableResult
    public func change(_ body: (RuleStore) throws -> String) rethrows -> String {
        try changing.withLock {
            let id = try body(store)
            edited(id)
            return id
        }
    }

    private func edited(_ id: String) {
        let isDelete = store.snapshot.rule(id: id) == nil
        state.withLock {
            $0.refused[id] = nil
            if isDelete, $0.waiting[id] != nil, $0.waiting[id]?.base == nil, $0.sent[id] == nil {
                // Made and deleted before the phone ever saw it.
                $0.waiting[id] = nil
            } else {
                $0.waiting[id] = Waiting(isDelete: isDelete, base: $0.waiting[id].map(\.base) ?? $0.onPhone[id])
            }
            save($0)
        }
    }

    public func isWaiting(_ id: String) -> Bool { state.withLock { $0.waiting[id] != nil } }
    public var waitingCount: Int { state.withLock { $0.waiting.count } }

    /// Why the phone refused the last edit of a rule.
    public func refusal(_ id: String) -> String? { state.withLock { $0.refused[id] } }

    /// Forgets the phone: nothing meant for it may reach the next one.
    public func reset() {
        changing.withLock {
            for folder in store.snapshot.folders { try? store.deleteFolder(id: folder.id) }
            state.withLock {
                $0 = State()
                save($0)
            }
        }
    }

    // MARK: Phone

    /// Takes over the phone's rules, except the ones with a waiting edit.
    public func received(_ rules: [LinkRule]) {
        changing.withLock {
            let waiting = state.withLock { state in
                state.onPhone = Dictionary(rules.map { ($0.rule.id, LinkVersion($0)) }, uniquingKeysWith: { $1 })
                for (id, version) in state.onPhone where state.waiting[id] != nil {
                    // An earlier edit arrived but its answer got lost: the next one builds on it.
                    if let sent = state.sent[id], sent?.fingerprint == version.fingerprint { state.waiting[id]?.base = version }
                }
                return state.waiting
            }
            let ids = Set(rules.map(\.rule.id))
            for rule in store.agentRules() where !ids.contains(rule.rule.id) && waiting[rule.rule.id] == nil {
                try? store.deleteRule(id: rule.rule.id)
            }
            for rule in rules where waiting[rule.rule.id] == nil && store.agentRule(id: rule.rule.id) != rule {
                try? store.upsert(rule)
            }
            for folder in store.snapshot.folders where folder.rules.isEmpty { try? store.deleteFolder(id: folder.id) }
        }
    }

    /// What to send now.
    public func edits() -> [LinkEdit] {
        changing.withLock {
            let rules = Dictionary(uniqueKeysWithValues: store.agentRules().map { ($0.rule.id, $0) })
            return state.withLock { state in
                state.waiting.compactMap { id, waiting in
                    if waiting.isDelete {
                        state.sent[id] = .some(nil)
                        return LinkEdit(id: id, change: .delete, base: waiting.base)
                    }
                    guard let rule = rules[id] else { return nil }
                    state.sent[id] = LinkVersion(rule)
                    return LinkEdit(id: id, change: .put(rule), base: waiting.base)
                }
            }
        }
    }

    /// The phone answered `edits`. Call before `received` with the rules it sends next.
    public func finished(done: [String], refused: [String: String]) {
        changing.withLock {
            let rules = Dictionary(uniqueKeysWithValues: store.agentRules().map { ($0.rule.id, $0) })
            state.withLock { state in
                for id in done {
                    guard let waiting = state.waiting[id], let sent = state.sent[id] else { continue }
                    state.onPhone[id] = sent
                    // Edited again while the first edit was on its way: the next one builds on what just arrived.
                    state.waiting[id] = rules[id].map(LinkVersion.init) == sent ? nil : Waiting(isDelete: waiting.isDelete, base: sent)
                    state.sent[id] = nil
                }
                for (id, reason) in refused {
                    state.waiting[id] = nil
                    state.sent[id] = nil
                    state.refused[id] = reason
                }
                save(state)
            }
        }
    }

    private func save(_ state: State) {
        try? JSONEncoder().encode(state.waiting).write(to: waitingFile, options: .atomic)
    }
}

/// The phone's side of agent edits.
public enum AgentEdits {
    /// Agents reach only rules an agent made, and never replace what the owner changed since. A new or changed rule is
    /// off unless `mayEnable`: the owner's setting on the phone.
    public static func apply(_ edits: [LinkEdit], to store: RuleStore, mayEnable: Bool) -> (done: [String], refused: [String: String]) {
        var done: [String] = []
        var refused: [String: String] = [:]
        for edit in edits {
            let existing = store.snapshot.rule(id: edit.id)
            if let existing, existing.createdBy != .agent || existing.needsReview {
                refused[edit.id] = "The owner made this rule."
                continue
            }
            let current = store.agentRule(id: edit.id)
            // The same content again only touches the switch: the answer to the first time got lost.
            let isSame = if case .put(let new) = edit.change { new.fingerprint == current?.fingerprint } else { false }
            if let current, current.fingerprint != edit.base?.fingerprint, !isSame {
                refused[edit.id] = "The owner changed this rule on the iPhone since. Read it again before editing."
                continue
            }
            do {
                switch edit.change {
                case .delete:
                    if existing != nil { try store.deleteRule(id: edit.id) }
                case .put(var new):
                    if current == nil, edit.base != nil {
                        refused[edit.id] = "The owner deleted this rule on the iPhone."
                        continue
                    }
                    guard new.rule.id == edit.id, new.rule.kind == .mapLocal || new.rule.kind == .script else {
                        refused[edit.id] = "Agents make only Map Local and script rules."
                        continue
                    }
                    _ = try RuleMatcher(rule: new.rule)
                    new.rule.imported = nil
                    if let current {
                        // Unless the agent flipped the switch, it stays as the owner has it now.
                        if edit.base == nil || edit.base?.enabled == new.rule.enabled { new.rule.enabled = current.rule.enabled }
                        // Turning off always works. Turning on, or changing a rule that is on, needs the permission.
                        if !mayEnable, !(isSame && current.rule.enabled) { new.rule.enabled = false }
                    } else if !mayEnable {
                        new.rule.enabled = false
                    }
                    try store.upsert(new)
                }
                done.append(edit.id)
            } catch {
                refused[edit.id] = String(describing: error)
            }
        }
        return (done, refused)
    }
}
