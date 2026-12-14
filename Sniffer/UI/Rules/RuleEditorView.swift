import AppKit
import SnifferCore
import SnifferRules
import SwiftUI

/// Edits one rule as a draft; Save (⌘S) writes the rule file and its body or script file.
struct RuleEditorView: View {
    let rule: Rule
    let model: AppModel
    let router: AppRouter
    let onDelete: (Rule) -> Void
    /// Turning a rule on goes through the window (agent-made rules need a confirmation).
    let onSetEnabled: (Rule, Bool) -> Void

    @State private var draft: Rule
    @State private var base: Rule
    @State private var content = ""
    @State private var savedContent = ""
    @State private var loaded = false
    /// The file on disk changed while there were unsaved edits.
    @State private var diskConflict = false

    init(rule: Rule, model: AppModel, router: AppRouter, onDelete: @escaping (Rule) -> Void,
         onSetEnabled: @escaping (Rule, Bool) -> Void) {
        self.rule = rule
        self.model = model
        self.router = router
        self.onDelete = onDelete
        self.onSetEnabled = onSetEnabled
        _draft = State(initialValue: rule)
        _base = State(initialValue: rule)
    }

    private var rules: RulesController { model.rules }
    private var isDirty: Bool { draft != base || content != savedContent }

    var body: some View {
        VStack(spacing: 0) {
            if diskConflict {
                HStack {
                    Label("Changed on disk while you were editing.", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    Spacer()
                    Button("Reload") { load(from: rule) }
                    Button("Keep Mine") {
                        // Compare against disk from now on, so Save writes these edits over it.
                        savedContent = rules.content(of: rule)
                        base = rule
                        draft.enabled = rule.enabled
                        diskConflict = false
                    }
                }
                .font(.callout)
                .padding(8)
                .background(Color.orange.opacity(0.15))
            }
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                    LabeledContent("Kind") {
                        HStack(spacing: 6) {
                            KindBadge(kind: draft.kind)
                            Text(Self.kindDescription(draft.kind))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let imported = rule.imported {
                        LabeledContent("Imported") {
                            HStack(spacing: 6) {
                                Badge(text: "IMPORTED", color: .orange)
                                Text("From \(imported.source). It can't run until you review it.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button("Review…") { onSetEnabled(rule, true) }
                            }
                        }
                    }
                    if draft.createdBy == .agent {
                        LabeledContent("Created by") {
                            HStack(spacing: 6) {
                                Badge(text: "AGENT", color: .orange)
                                if !rule.enabled {
                                    Text("Review it, then turn it on.").font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    Toggle("On", isOn: Binding(get: { rule.enabled && !rule.needsReview }, set: { onSetEnabled(rule, $0) }))
                        .disabled(diskConflict)
                        .help(diskConflict ? "Reload or keep your edits first" : "")
                }
                MatchSection(draft: $draft, store: model.capture.store)
                switch draft.kind {
                case .mapLocal:
                    MapLocalSection(draft: $draft, content: $content, contentURL: rules.contentURL(of: rule))
                case .script:
                    ScriptSection(rule: rule, source: $content, model: model)
                case .mapRemote:
                    MapRemoteSection(draft: $draft)
                case .block:
                    BlockSection(draft: $draft)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Delete Rule…", role: .destructive) { onDelete(rule) }
                Spacer()
                if isDirty {
                    Text("Edited — saved when you switch rules or close the window")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Button("Revert") { load(from: rule) }
                    .disabled(!isDirty)
                Button("Save") { save() }
                    .keyboardShortcut("s")
                    .buttonStyle(.borderedProminent)
                    .disabled(!isDirty || !Self.canSave(draft))
            }
            .padding(10)
        }
        .onAppear {
            if !loaded { load(from: rule) }
        }
        .onDisappear {
            // Autosave when switching rules or closing the window.
            if isDirty, !diskConflict, Self.canSave(draft) { save() }
            if router.editedRuleID == rule.id { router.editedRuleID = nil }
        }
        .onChange(of: isDirty) { _, dirty in
            router.editedRuleID = dirty ? rule.id : (router.editedRuleID == rule.id ? nil : router.editedRuleID)
        }
        .onChange(of: rule) { _, newValue in
            // Changes from disk (an agent, a text editor) or the sidebar toggle.
            // Fields the window changes (on/off, review, order, file names after a move) are not edits.
            let incoming = Self.withLiveFields(newValue, from: base)
            if incoming == base {
                draft = Self.withLiveFields(draft, from: newValue)
                base = Self.withLiveFields(base, from: newValue)
            } else if isDirty {
                diskConflict = true
            } else {
                load(from: newValue)
            }
        }
        .task(id: rule.id) {
            // Body and script files can change without the rule file changing: check the file every second.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard loaded, !diskConflict else { continue }
                let disk = rules.content(of: rule)
                guard disk != savedContent else { continue }
                if content == savedContent {
                    content = disk
                    savedContent = disk
                } else {
                    diskConflict = true
                }
            }
        }
    }

    private func load(from rule: Rule) {
        diskConflict = false
        draft = rule
        base = rule
        let text = rules.content(of: rule)
        content = text
        savedContent = text
        loaded = true
    }

    private func save() {
        // On/off, the import review, order and file names follow the live rule, never the draft.
        var toSave = Self.withLiveFields(draft, from: rule)
        toSave.name = toSave.name.trimmingCharacters(in: .whitespaces).isEmpty ? toSave.pattern : toSave.name
        if toSave.method?.isEmpty == true { toSave.method = nil }
        rules.updateRule(toSave, content: content != savedContent ? content : nil)
        guard rules.failure == nil else { return }
        // The controller publishes the saved rule asynchronously; compare against what was written.
        draft = toSave
        base = toSave
        savedContent = content
    }
}

extension RuleEditorView {
    /// `rule` with the fields only the Rules window changes taken from `live`.
    static func withLiveFields(_ rule: Rule, from live: Rule) -> Rule {
        var copy = rule
        copy.enabled = live.enabled
        copy.imported = live.imported
        copy.order = live.order
        if copy.kind == .mapLocal, live.kind == .mapLocal { copy.mapLocal?.bodyFile = live.mapLocal?.bodyFile }
        if copy.kind == .script, live.kind == .script { copy.script = live.script }
        return copy
    }

    static func kindDescription(_ kind: RuleKind) -> String {
        switch kind {
        case .mapLocal: "Map Local: answers from a local file; the request never reaches the server."
        case .mapRemote: "Map Remote: sends the request to another server."
        case .block: "Block: answers with an error or drops the connection; the server isn't contacted."
        case .script: "Script: JavaScript hooks change the request or the response."
        }
    }

    /// Whether the draft can be saved: a pattern, and valid kind settings.
    static func canSave(_ draft: Rule) -> Bool {
        guard !draft.pattern.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if draft.kind == .mapRemote {
            return (try? MapRemote.validate(draft.mapRemote?.destination ?? "")) != nil
        }
        return true
    }
}

// MARK: - Map Remote

private struct MapRemoteSection: View {
    @Binding var draft: Rule

    private var config: Binding<MapRemoteConfig> {
        Binding(get: { draft.mapRemote ?? MapRemoteConfig(destination: "") }, set: { draft.mapRemote = $0 })
    }

    private var error: String? {
        do {
            try MapRemote.validate(config.wrappedValue.destination)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// A URL the pattern matches, to show what the rule does.
    private var example: (from: String, to: String)? {
        guard draft.patternKind == .wildcard else { return nil }
        var sample = draft.pattern.replacingOccurrences(of: "*", with: "example").replacingOccurrences(of: "?", with: "x")
        if !sample.contains("://") { sample = "https://" + sample }
        guard let rewritten = try? MapRemote.apply(config.wrappedValue, to: RuleRequest(method: "GET", url: sample)) else { return nil }
        return (sample, rewritten.url)
    }

    var body: some View {
        Section {
            LabeledContent("Destination") {
                TextField("Destination", text: config.destination, prompt: Text("http://localhost:3000"))
                    .labelsHidden()
                    .font(.body.monospaced())
            }
            Toggle("Keep the request's path", isOn: config.preservePath)
                .help("On: the request's path follows the destination's path (/api + /v1/me = /api/v1/me). Off: the destination's path replaces it.")
            Toggle("Keep the request's query", isOn: config.preserveQuery)
                .help("On: the destination's query items, then the request's. Off: only the destination's query.")
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            } else if let example {
                VStack(alignment: .leading, spacing: 2) {
                    Text(example.from).foregroundStyle(.secondary)
                    Text("→ \(example.to)")
                }
                .font(.callout.monospaced())
                .textSelection(.enabled)
            }
        } header: {
            Text("Send to")
        } footer: {
            Text("Scheme, host and port come from the destination; the Host header follows. Patterns match the URL the app sent, before any script changes it. HTTPS servers need a certificate the Mac trusts.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Block

private struct BlockSection: View {
    @Binding var draft: Rule

    private var config: Binding<BlockConfig> {
        Binding(get: { draft.block ?? BlockConfig() }, set: { draft.block = $0 })
    }

    var body: some View {
        Section {
            Picker("Action", selection: config.action) {
                Text("Answer with an error status").tag(BlockAction.respond)
                Text("Drop the connection").tag(BlockAction.drop)
            }
            .pickerStyle(.radioGroup)
            if config.wrappedValue.action == .respond {
                LabeledContent("Status") {
                    HStack {
                        TextField("Status", value: Binding(get: { config.wrappedValue.status },
                                                          set: { config.wrappedValue.status = min(max($0, 400), 599) }),
                                  format: .number.grouping(.never))
                            .labelsHidden()
                            .frame(width: 80)
                        Text("400–599, 403 by default").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Block")
        } footer: {
            Text("The server is never contacted. HTTPS requests are seen only for hosts Sniffer decodes; other HTTPS hosts pass through untouched.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Match

private struct MatchSection: View {
    @Binding var draft: Rule
    let store: TrafficStore

    @State private var matchCount: Int?

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    private var patternError: String? {
        do {
            _ = try RuleMatcher(pattern: draft.pattern, kind: draft.patternKind, method: draft.method)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    var body: some View {
        Section("Match") {
            Picker("Method", selection: Binding(get: { draft.method?.uppercased() ?? "" }, set: { draft.method = $0.isEmpty ? nil : $0 })) {
                Text("Any method").tag("")
                Divider()
                ForEach(Self.methods, id: \.self) { Text($0).tag($0) }
                if let method = draft.method?.uppercased(), !method.isEmpty, !Self.methods.contains(method) {
                    Text(method).tag(method)
                }
            }
            LabeledContent("URL pattern") {
                TextField("URL pattern", text: $draft.pattern, prompt: Text("api.example.com/v1/*"))
                    .labelsHidden()
                    .font(.body.monospaced())
            }
            Picker("Pattern type", selection: $draft.patternKind) {
                Text("Wildcard").tag(PatternKind.wildcard)
                Text("Regular expression").tag(PatternKind.regex)
            }
            .pickerStyle(.segmented)
            if let patternError {
                Text(patternError).font(.callout).foregroundStyle(.red)
            } else {
                Text(hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: "\(draft.pattern)|\(draft.patternKind.rawValue)|\(draft.method ?? "")") {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let matcher = try? RuleMatcher(pattern: draft.pattern, kind: draft.patternKind, method: draft.method) else {
                matchCount = nil
                return
            }
            let exchanges = store.exchanges
            matchCount = await Task.detached(priority: .utility) {
                exchanges.reduce(0) { $1.kind == .http && matcher.matches(method: $1.method, url: $1.url) ? $0 + 1 : $0 }
            }.value
        }
    }

    private var hint: String {
        let base = draft.patternKind == .wildcard
            ? "* matches anything, including /. Without a scheme it matches http and https; without a query, any query."
            : "Searched in the full URL; use ^ and $ to anchor."
        guard let matchCount else { return base }
        return base + " Matches \(matchCount) captured \(matchCount == 1 ? "request" : "requests")."
    }
}

// MARK: - Map Local

private struct MapLocalSection: View {
    @Binding var draft: Rule
    @Binding var content: String
    let contentURL: URL?

    private var config: Binding<MapLocalConfig> {
        Binding(get: { draft.mapLocal ?? MapLocalConfig() }, set: { draft.mapLocal = $0 })
    }

    var body: some View {
        Section("Response") {
            LabeledContent("Status") {
                HStack {
                    TextField("Status", value: Binding(get: { config.wrappedValue.status },
                                                      set: { config.wrappedValue.status = min(max($0, 200), 599) }),
                              format: .number.grouping(.never))
                        .labelsHidden()
                        .frame(width: 80)
                    Text("200–599").font(.callout).foregroundStyle(.secondary)
                }
            }
            LabeledContent("Delay") {
                HStack {
                    TextField("Delay", value: Binding(get: { config.wrappedValue.delayMs ?? 0 },
                                                     set: { config.wrappedValue.delayMs = $0 > 0 ? min($0, RuleEngine.maxDelayMs) : nil }),
                              format: .number.grouping(.never))
                        .labelsHidden()
                        .frame(width: 80)
                    Text("ms").foregroundStyle(.secondary)
                }
            }
        }
        Section {
            ForEach(config.wrappedValue.headers.indices, id: \.self) { index in
                HStack {
                    TextField("Name", text: headerBinding(index, \.name), prompt: Text("Name"))
                        .labelsHidden()
                        .frame(maxWidth: 200)
                    TextField("Value", text: headerBinding(index, \.value), prompt: Text("Value"))
                        .labelsHidden()
                    Button {
                        config.wrappedValue.headers.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove header")
                }
                .font(.body.monospaced())
            }
            Button("Add Header") { config.wrappedValue.headers.append(RuleHeader(name: "", value: "")) }
        } header: {
            Text("Headers")
        }
        Section {
            CodeTextView(text: $content, language: SyntaxLanguage.guessJSON(content), accessibilityLabel: "Response body")
                .frame(minHeight: 220, idealHeight: 300)
            HStack {
                Text(contentURL?.lastPathComponent ?? "Saved next to the rule on first save")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                if let contentURL {
                    Button("Open in Editor") { NSWorkspace.shared.open(contentURL) }
                }
            }
            Text("The request never reaches the server. Edits to the file apply on the next request.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } header: {
            Text("Body")
        }
    }

    private func headerBinding(_ index: Int, _ keyPath: WritableKeyPath<RuleHeader, String>) -> Binding<String> {
        Binding(
            get: { config.wrappedValue.headers.indices.contains(index) ? config.wrappedValue.headers[index][keyPath: keyPath] : "" },
            set: { value in
                guard config.wrappedValue.headers.indices.contains(index) else { return }
                config.wrappedValue.headers[index][keyPath: keyPath] = value
            }
        )
    }
}

// MARK: - Script

private struct ScriptSection: View {
    let rule: Rule
    @Binding var source: String
    let model: AppModel

    @State private var testID: Exchange.ID?
    @State private var running = false
    @State private var result: ScriptTestResult?
    @State private var testedOn: Exchange?
    @State private var confirmTemplate = false

    /// Snapshot of captured requests to test on, matching ones first. Refreshed on demand, not on every capture.
    @State private var candidates: [Exchange] = []

    private func loadCandidates() {
        let all = model.capture.store.exchanges.suffix(2000).filter { $0.kind == .http && $0.statusCode != nil }
        let matcher = try? RuleMatcher(rule: rule)
        let matching = all.filter { matcher?.matches(method: $0.method, url: $0.url) == true }
        let others = all.filter { matcher?.matches(method: $0.method, url: $0.url) != true }
        candidates = Array(matching.reversed().prefix(100)) + Array(others.reversed().prefix(100))
        if let testID, !candidates.contains(where: { $0.id == testID }) { self.testID = nil }
        if testID == nil { testID = candidates.first.map(\.id) }
    }

    var body: some View {
        Section {
            CodeTextView(text: $source, wrapsLines: false, language: .javascript, accessibilityLabel: "Script source")
                .frame(minHeight: 280, idealHeight: 360)
            HStack {
                Button("Insert Template") {
                    if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        source = RuleDrafts.scriptTemplate
                    } else {
                        confirmTemplate = true
                    }
                }
                Button("Reset State") { model.rules.resetState(of: rule) }
                    .help("Clear ctx.state for this rule")
                Spacer()
                if let url = model.rules.contentURL(of: rule) {
                    Button("Open in Editor") { NSWorkspace.shared.open(url) }
                }
            }
        } header: {
            Text("Script")
        } footer: {
            HStack(alignment: .firstTextBaseline) {
                Text("Hooks: onRequest(req, ctx) and onResponse(req, res, ctx). Helpers: jwt, base64, now(), uuid(), delay(ms), console.log.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                ScriptingHelpButton()
            }
        }
        .confirmationDialog("Replace the script with the template?", isPresented: $confirmTemplate) {
            Button("Replace", role: .destructive) { source = RuleDrafts.scriptTemplate }
        }

        Section {
            if candidates.isEmpty {
                Text("No captured requests with a response yet. Capture some traffic, then test the script on it.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Captured request", selection: $testID) {
                    Text("Choose…").tag(Exchange.ID?.none)
                    ForEach(candidates) { exchange in
                        Text("#\(String(exchange.id)) \(exchange.method) \(exchange.host)\(ExchangeFormatting.path(exchange)) · \(ExchangeFormatting.status(exchange))")
                            .tag(Exchange.ID?.some(exchange.id))
                    }
                }
                HStack {
                    Text("Runs the unsaved script; delays are not slept and state isn't kept.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if running { ProgressView().controlSize(.small) }
                    Button("Run Test") { runTest() }
                        .disabled(testID == nil || running)
                        .keyboardShortcut("r")
                }
            }
            if let result, let testedOn {
                TestResultView(result: result, exchange: testedOn)
            }
        } header: {
            HStack {
                Text("Test")
                Spacer()
                Button {
                    loadCandidates()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reload captured requests")
                .accessibilityLabel("Reload captured requests")
            }
        }
        .onAppear(perform: loadCandidates)
    }

    private func runTest() {
        guard let testID, let exchange = model.capture.store.exchange(id: testID) ?? candidates.first(where: { $0.id == testID }) else { return }
        running = true
        Task {
            result = await model.rules.testScript(source, on: exchange)
            testedOn = exchange
            running = false
        }
    }
}

private struct TestResultView: View {
    let result: ScriptTestResult
    let exchange: Exchange

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = result.error {
                Label(error, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if !result.definesOnRequest, !result.definesOnResponse, result.error == nil {
                Text("The script defines neither onRequest nor onResponse.").foregroundStyle(.secondary)
            }
            if let outcome = result.requestOutcome {
                switch outcome {
                case .forward(let request):
                    let changed = request.method != exchange.method || request.url != exchange.url
                        || request.body != exchange.requestBody.data
                        || request.headers.map { "\($0.name):\($0.value)" } != exchange.requestHeaders.map { "\($0.name):\($0.value)" }
                    labeled("onRequest", changed ? "forwards a changed request: \(request.method) \(request.url)" : "forwards the request unchanged")
                case .respond(let response):
                    labeled("onRequest", "answers \(response.status) without contacting the server")
                    bodyPreview(response.body)
                }
            } else if result.definesOnRequest {
                labeled("onRequest", "failed; the request passes through unchanged")
            }
            if let response = result.response {
                let changed = response.status != exchange.statusCode || response.body != exchange.responseBody.data
                labeled("onResponse", changed ? "returns status \(response.status)\(response.body != exchange.responseBody.data ? " and a changed body" : "")" : "leaves the response unchanged")
                if response.body != exchange.responseBody.data { bodyPreview(response.body) }
            }
            if result.delayMs > 0 {
                labeled("Delay", "\(result.delayMs) ms")
            }
            if !result.logs.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(result.logs) { entry in
                        Text(entry.message)
                            .font(.callout.monospaced())
                            .foregroundStyle(entry.level == .error ? .red : entry.level == .warning ? .orange : .primary)
                    }
                }
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            }
        }
    }

    private func labeled(_ title: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.callout.monospaced().weight(.semibold))
            Text(text).font(.callout).textSelection(.enabled)
        }
    }

    private func bodyPreview(_ data: Data) -> some View {
        let text = String(data: data.prefix(4096), encoding: .utf8) ?? "[\(data.count) bytes of binary data]"
        return Text(text)
            .font(.callout.monospaced())
            .lineLimit(12)
            .textSelection(.enabled)
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }
}
