import AppKit
import SnifferRules
import SwiftUI

// MARK: - Import

/// Import, then review: the archive's summary first; after importing, the review of its rules.
struct ArchiveImportFlow: View {
    let request: ArchiveImportRequest
    let rules: RulesController
    /// Called when the flow ends; the imported folder (if any) is passed for selection.
    var onFinish: (RuleFolder?) -> Void

    @State private var imported: RuleFolder?

    init(request: ArchiveImportRequest, rules: RulesController, onFinish: @escaping (RuleFolder?) -> Void) {
        self.request = request
        self.rules = rules
        self.onFinish = onFinish
    }

    /// For hosts that only need to know when it's over.
    init(request: ArchiveImportRequest, rules: RulesController, onDone: @escaping () -> Void) {
        self.init(request: request, rules: rules, onFinish: { _ in onDone() })
    }

    var body: some View {
        if let imported {
            let pending = rules.folders.first { $0.id == imported.id }?.rulesNeedingReview ?? []
            ImportReviewView(
                title: "Turn on rules from “\(imported.name)”?",
                rules: pending,
                controller: rules,
                cancelTitle: "Later",
                done: { onFinish(imported) }
            )
        } else {
            ArchiveImportView(request: request, rules: rules, cancel: { onFinish(nil) }) { folder in
                if folder.rulesNeedingReview.isEmpty {
                    onFinish(folder)
                } else {
                    imported = folder
                }
            }
        }
    }
}

/// What an archive holds, before anything is written. Import adds the folder with every rule off.
struct ArchiveImportView: View {
    let request: ArchiveImportRequest
    let rules: RulesController
    let cancel: () -> Void
    let imported: (RuleFolder) -> Void

    @State private var replace = true

    private var contents: RuleArchive.Contents { request.contents }
    private var earlier: RuleFolder? { rules.folderImported(from: contents) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import “\(contents.folderName)”?").font(.title3.bold())
            Text("\(request.url.lastPathComponent) · exported \(contents.exportedAt.formatted(date: .abbreviated, time: .shortened)) · \(contents.rules.count) \(contents.rules.count == 1 ? "rule" : "rules")")
                .foregroundStyle(.secondary)
            List(contents.rules) { preview in
                HStack(spacing: 8) {
                    KindBadge(kind: preview.rule.kind)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(preview.rule.name).lineLimit(1)
                        Text(RuleText.match(preview.rule))
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let target = RuleText.target(preview.rule) {
                            Text(target).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .listStyle(.bordered)
            .frame(minHeight: 180)
            if let earlier {
                Picker("This archive was imported before as “\(earlier.name)”", selection: $replace) {
                    Text("Replace “\(earlier.name)” with this version").tag(true)
                    Text("Add as a new folder").tag(false)
                }
                .pickerStyle(.radioGroup)
            }
            if !contents.unusedFiles.isEmpty {
                Text("Ignored files no rule uses: \(contents.unusedFiles.prefix(5).joined(separator: ", "))\(contents.unusedFiles.count > 5 ? "…" : "")")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Label("Rules arrive switched off. Nothing in the archive runs until you review it and turn rules on.",
                  systemImage: "lock.shield")
                .font(.callout)
            if let failure = rules.failure {
                Text(failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(earlier != nil && replace ? "Replace" : "Import") {
                    let target = replace ? earlier : nil
                    if let folder = rules.importArchive(contents, source: request.url.lastPathComponent, replacing: target) {
                        imported(folder)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 440, idealHeight: 520)
    }
}

// MARK: - Review

/// Everything an imported rule does, with a checkbox per rule. Confirming clears the "Imported"
/// state of all listed rules and turns on the checked ones.
struct ImportReviewView: View {
    let title: String
    let rules: [Rule]
    let controller: RulesController
    var cancelTitle = "Cancel"
    let done: () -> Void

    @State private var selected: Set<String>

    init(title: String, rules: [Rule], controller: RulesController, cancelTitle: String = "Cancel", done: @escaping () -> Void) {
        self.title = title
        self.rules = rules
        self.controller = controller
        self.cancelTitle = cancelTitle
        self.done = done
        // Only Block rules (which can't leak or inject anything) are checked in advance: Map Local
        // answers can set cookies, redirect or serve pages and scripts, and scripts and Map Remote run
        // code or send traffic elsewhere.
        _selected = State(initialValue: Set(rules.filter {
            ($0.imported?.enabledInArchive ?? true) && $0.kind == .block
        }.map(\.id)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.title3.bold())
                Spacer()
                if rules.count > 1 {
                    Button(selected.count == rules.count ? "Uncheck All" : "Check All") {
                        selected = selected.count == rules.count ? [] : Set(rules.map(\.id))
                    }
                    .buttonStyle(.link)
                }
            }
            Text("These rules came from \(source). Check what each one does before it changes your traffic: scripts can read and change requests, including tokens and cookies.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(rules) { rule in
                        ReviewedRule(rule: rule, content: controller.content(of: rule), isOn: Binding(
                            get: { selected.contains(rule.id) },
                            set: { on in if on { selected.insert(rule.id) } else { selected.remove(rule.id) } }
                        ))
                        Divider()
                    }
                }
                .padding(.vertical, 4)
            }
            HStack {
                Text("Unchecked rules stay off and keep waiting for review.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(cancelTitle, role: .cancel, action: done)
                    .keyboardShortcut(.cancelAction)
                Button("Turn On \(selected.count) \(selected.count == 1 ? "Rule" : "Rules")") {
                    // Only checked rules count as reviewed; the rest keep their Imported badge.
                    controller.approveImported(rules.filter { selected.contains($0.id) }, enable: selected)
                    done()
                }
                // No default action: Return must never approve someone else's rules.
                .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 680, minHeight: 520, idealHeight: 640)
    }

    private var source: String {
        let sources = Set(rules.compactMap { $0.imported?.source })
        return sources.count == 1 ? "“\(sources.first!)”" : "an imported archive"
    }
}

private struct ReviewedRule: View {
    let rule: Rule
    let content: String
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $isOn) {
                HStack(spacing: 6) {
                    KindBadge(kind: rule.kind)
                    Text(rule.name).font(.headline)
                }
            }
            .toggleStyle(.checkbox)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
                GridRow {
                    Text("Matches").foregroundStyle(.secondary)
                    Text(RuleText.match(rule)).font(.callout.monospaced()).textSelection(.enabled)
                }
                if let target = RuleText.target(rule) {
                    GridRow {
                        Text("Does").foregroundStyle(.secondary)
                        Text(target).textSelection(.enabled)
                    }
                }
                if rule.kind == .mapLocal {
                    let config = rule.mapLocal ?? MapLocalConfig()
                    GridRow {
                        Text("Status").foregroundStyle(.secondary)
                        Text("\(config.status)").font(.callout.monospaced()).textSelection(.enabled)
                    }
                    GridRow {
                        Text("Headers").foregroundStyle(.secondary)
                        if config.headers.isEmpty {
                            Text("None").foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 1) {
                                ForEach(Array(config.headers.enumerated()), id: \.offset) { _, header in
                                    Text("\(header.name): \(header.value)")
                                        .font(.callout.monospaced())
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            }
            .font(.callout)
            ForEach(RuleText.warnings(rule), id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            RuleURLList(urls: RuleText.urls(in: content + "\n" + RuleText.headerText(rule)),
                        place: rule.kind == .script ? "script" : "headers and body")
            if rule.kind == .script || rule.kind == .mapLocal {
                // Code is shown whole: scripts, and bodies a browser would run (HTML, JavaScript, SVG).
                // Other long bodies are cut for display only.
                let showsWhole = rule.kind == .script || RuleText.isActiveContent(rule)
                let limit = showsWhole ? Int.max : 20_000
                if content.count > limit {
                    Text("Showing the first 20,000 of \(content.count) characters of the body.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                CodeTextView(content.isEmpty ? "(empty)" : String(content.prefix(limit)), wrapsLines: true,
                             accessibilityLabel: rule.kind == .script ? "Script of \(rule.name)" : "Body of \(rule.name)")
                    .frame(minHeight: showsWhole ? 180 : 90, maxHeight: showsWhole ? 320 : 160)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            }
        }
    }
}

/// The URLs a rule mentions, shown in full before it's turned on: long ones wrap, a long list scrolls.
struct RuleURLList: View {
    let urls: [String]
    let place: String
    @State private var height: CGFloat = 20

    var body: some View {
        if !urls.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(urls.count) \(urls.count == 1 ? "URL" : "URLs") in the \(place), requests may be sent there:")
                    .foregroundStyle(.orange)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(urls, id: \.self) { url in
                            Text(url)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(height, 140))
            }
            .font(.callout)
        }
    }
}

// MARK: - Export

/// What goes into the archive and a warning about secrets in bodies.
struct ExportFolderSheet: View {
    let folder: RuleFolder
    let rules: RulesController
    let done: () -> Void

    private var bodies: Int { folder.rules.filter { $0.kind == .mapLocal && $0.mapLocal?.bodyFile != nil }.count }
    private var scripts: Int { folder.rules.filter { $0.kind == .script }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export “\(folder.name)”").font(.title3.bold())
            Text("Saves the folder as one .snifferrules file. Send it to a colleague: they open it in Sniffer, review the rules and turn them on.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(RuleKind.allCases, id: \.self) { kind in
                    let count = folder.rules.filter { $0.kind == kind }.count
                    if count > 0 {
                        GridRow {
                            KindBadge(kind: kind)
                            Text("\(count) \(kind.title) \(count == 1 ? "rule" : "rules")")
                        }
                    }
                }
            }
            if bodies + scripts > 0 {
                Label {
                    Text("Map Local bodies and scripts go into the file exactly as they are. Bodies copied from captured responses may contain tokens, cookies or personal data. Check them before you send the file.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.callout)
            }
            Text("No captured traffic is included, only the folder's rules and the files they use. On/off states are kept; the receiver still reviews every rule.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = rules.failure {
                Text(failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: done)
                    .keyboardShortcut(.cancelAction)
                Button("Export…") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(folder.rules.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func save() {
        let panel = NSSavePanel()
        panel.title = "Export Rules"
        panel.allowedContentTypes = [.snifferRules]
        panel.nameFieldStringValue = RuleText.fileName(folder.name) + "." + RuleArchive.fileExtension
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if rules.exportFolder(folder, to: url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            done()
        }
    }
}

// MARK: - Text

/// Short descriptions of rules for lists and sheets.
enum RuleText {
    /// `GET api.x.com/v1/*` or `Any method api.x.com/*`.
    static func match(_ rule: Rule) -> String {
        let method = rule.method.flatMap { $0.isEmpty || $0 == "*" ? nil : $0.uppercased() }
        let kind = rule.patternKind == .regex ? " (regex)" : ""
        return "\(method ?? "Any") \(rule.pattern)\(kind)"
    }

    /// What the rule does beyond matching, in a few words.
    static func target(_ rule: Rule) -> String? {
        switch rule.kind {
        case .mapLocal:
            let status = rule.mapLocal?.status ?? 200
            return "Answers \(status) from \(rule.mapLocal?.bodyFile ?? "an empty body"); the server isn't contacted"
        case .mapRemote:
            guard let config = rule.mapRemote else { return nil }
            var extras: [String] = []
            if !config.preservePath { extras.append("path replaced") }
            if !config.preserveQuery { extras.append("query dropped") }
            return "Sends requests to \(config.destination)" + (extras.isEmpty ? "" : " (\(extras.joined(separator: ", ")))")
        case .block:
            let config = rule.block ?? BlockConfig()
            return config.action == .drop ? "Drops the connection" : "Answers \(config.status); the server isn't contacted"
        case .script:
            return rule.script.map { "Runs \($0.file)" }
        }
    }

    /// For Map Remote: where cookies and Authorization headers will go.
    static func redirectWarning(_ rule: Rule) -> String? {
        guard rule.kind == .mapRemote, let destination = rule.mapRemote?.destination else { return nil }
        let plain = destination.lowercased().hasPrefix("http://")
        return "Matching requests, with their cookies and Authorization headers, are sent to \(destination)"
            + (plain ? " over plain HTTP." : ".") + " Turn it on only if you trust that server."
    }

    /// Everything risky about an imported rule: redirects, cookies, content a browser runs.
    static func warnings(_ rule: Rule) -> [String] {
        if let redirect = redirectWarning(rule) { return [redirect] }
        guard rule.kind == .mapLocal, let config = rule.mapLocal else { return [] }
        var result: [String] = []
        if (300...399).contains(config.status), let location = header("Location", in: config) {
            result.append("Answers with a redirect to \(location): the app or browser follows it.")
        }
        let cookies = config.headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame }
        if !cookies.isEmpty {
            result.append("Sets \(cookies.count == 1 ? "a cookie" : "\(cookies.count) cookies") for the matching site: it can replace your session.")
        }
        if isActiveContent(rule) {
            result.append("Answers with HTML, JavaScript or SVG: a browser or web view runs it as if the real site sent it. Read the whole body below.")
        }
        return result
    }

    /// Map Local answers a browser would execute: HTML, JavaScript or SVG, by Content-Type or body file name.
    static func isActiveContent(_ rule: Rule) -> Bool {
        guard rule.kind == .mapLocal, let config = rule.mapLocal else { return false }
        let type = header("Content-Type", in: config)?.lowercased() ?? ""
        let byType = ["html", "javascript", "ecmascript", "svg"].contains { type.contains($0) }
        let ext = ((config.bodyFile ?? "") as NSString).pathExtension.lowercased()
        return byType || ["html", "htm", "js", "svg"].contains(ext)
    }

    /// Map Local headers as `Name: value` lines, for URL search.
    static func headerText(_ rule: Rule) -> String {
        (rule.mapLocal?.headers ?? []).map { "\($0.name): \($0.value)" }.joined(separator: "\n")
    }

    private static func header(_ name: String, in config: MapLocalConfig) -> String? {
        config.headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// `http(s)://` URLs written in a script or body.
    static func urls(in text: String) -> [String] {
        let pattern = #"https?://[^\s"'`)<>]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }.filter { seen.insert($0).inserted }
    }

    /// A folder name usable as a file name.
    static func fileName(_ name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : $0 }
        let result = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return result.isEmpty ? "Rules" : result
    }
}
