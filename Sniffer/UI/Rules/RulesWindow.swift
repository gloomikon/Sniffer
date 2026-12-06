import AppKit
import SnifferRules
import SwiftUI

/// Rules: folders and rules on the left, the editor on the right, rule logs at the bottom.
struct RulesWindow: View {
    let model: AppModel
    @Environment(AppRouter.self) private var router

    @State private var renaming: RuleFolder?
    @State private var renameText = ""
    @State private var deletingFolder: RuleFolder?
    @State private var deletingRule: Rule?
    /// An agent-made rule waiting for the owner to confirm turning it on.
    @State private var confirmingAgentRule: Rule?

    private var rules: RulesController { model.rules }

    var body: some View {
        @Bindable var router = router
        NavigationSplitView {
            sidebar(selection: $router.selectedRuleID)
                .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
        } detail: {
            VSplitView {
                VStack(spacing: 0) {
                    if let failure = rules.failure {
                        Banner(text: failure, color: .red)
                    }
                    if let id = router.selectedRuleID, let rule = rules.rule(id: id) {
                        RuleEditorView(rule: rule, model: model, router: router,
                                       onDelete: { deletingRule = $0 },
                                       onSetEnabled: { setEnabled($0, $1) })
                            .id(rule.id)
                    } else {
                        ContentUnavailableView {
                            Label(rules.folders.isEmpty ? "No rules yet" : "No rule selected", systemImage: "wand.and.stars")
                        } description: {
                            Text("Rules answer requests from local files (Map Local) or change them with JavaScript (Script). Right-click a request in the main window to start from real traffic.")
                        } actions: {
                            newRuleMenu
                        }
                    }
                }
                .frame(minHeight: 300, maxHeight: .infinity)
                RuleLogsView(rules: rules, selectedRuleID: router.selectedRuleID)
                    .frame(minHeight: 100, idealHeight: 170)
            }
        }
        .navigationTitle("Rules")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem { newRuleMenu }
            ToolbarItem {
                Button {
                    newFolder()
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .help("New folder")
            }
            ToolbarItem {
                Button {
                    if let url = rules.rootURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .help("Show the rules folder in Finder")
                .disabled(rules.rootURL == nil)
            }
        }
        .alert("Rename folder", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let folder = renaming, !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
                    rules.renameFolder(folder, to: renameText.trimmingCharacters(in: .whitespaces))
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog(
            "Delete “\(deletingFolder?.name ?? "")” and its \(deletingFolder?.rules.count ?? 0) rules?",
            isPresented: Binding(get: { deletingFolder != nil }, set: { if !$0 { deletingFolder = nil } })
        ) {
            Button("Delete Folder", role: .destructive) {
                if let folder = deletingFolder { rules.deleteFolder(folder) }
                deletingFolder = nil
            }
        } message: {
            Text("The folder and its files are removed from disk.")
        }
        .sheet(item: $confirmingAgentRule) { rule in
            AgentRuleConfirmation(rule: rule, source: rules.content(of: rule)) {
                rules.setRuleEnabled(rule, true)
                confirmingAgentRule = nil
            } cancel: {
                confirmingAgentRule = nil
            }
        }
        .confirmationDialog(
            "Delete the rule “\(deletingRule?.name ?? "")”?",
            isPresented: Binding(get: { deletingRule != nil }, set: { if !$0 { deletingRule = nil } })
        ) {
            Button("Delete Rule", role: .destructive) {
                if let rule = deletingRule {
                    if router.selectedRuleID == rule.id { router.selectedRuleID = nil }
                    rules.deleteRule(rule)
                }
                deletingRule = nil
            }
        } message: {
            Text("The rule file and its body or script file are removed from disk.")
        }
    }

    private var subtitle: String {
        let on = rules.enabledRuleCount
        let folders = rules.folders.filter { $0.enabled && $0.rules.contains(where: \.enabled) }.count
        return on == 0 ? "No active rules" : "\(on) active in \(folders) \(folders == 1 ? "folder" : "folders")"
    }

    /// Agent-made rules are turned on only after the owner has seen what they do.
    private func setEnabled(_ rule: Rule, _ enabled: Bool) {
        if enabled, rule.createdBy == .agent {
            confirmingAgentRule = rule
        } else {
            rules.setRuleEnabled(rule, enabled)
        }
    }

    private var newRuleMenu: some View {
        Menu {
            Button("Map Local Rule") { newRule(.mapLocal) }
            Button("Script Rule") { newRule(.script) }
        } label: {
            Label("New Rule", systemImage: "plus")
        }
        .help("New rule")
        .fixedSize()
    }

    // MARK: Sidebar

    private func sidebar(selection: Binding<String?>) -> some View {
        List(selection: selection) {
            ForEach(rules.folders) { folder in
                Section {
                    ForEach(folder.rules) { rule in
                        RuleRow(rule: rule, folderEnabled: folder.enabled, edited: router.editedRuleID == rule.id) { setEnabled(rule, $0) }
                            .tag(Optional(rule.id))
                            .contextMenu {
                                Button(rule.enabled ? "Turn Off" : "Turn On") { setEnabled(rule, !rule.enabled) }
                                if let url = rules.contentURL(of: rule) {
                                    Button("Open \(rule.kind == .script ? "Script" : "Body") in Editor") { NSWorkspace.shared.open(url) }
                                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                }
                                Divider()
                                Button("Delete…", role: .destructive) { deletingRule = rule }
                            }
                    }
                    if folder.rules.isEmpty {
                        Text("Empty folder").font(.caption).foregroundStyle(.tertiary)
                    }
                } header: {
                    FolderHeader(folder: folder) { rules.setFolderEnabled(folder, $0) }
                        .contextMenu {
                            Button("New Map Local Rule") { newRule(.mapLocal, in: folder.id) }
                            Button("New Script Rule") { newRule(.script, in: folder.id) }
                            Divider()
                            Button("Rename…") {
                                renameText = folder.name
                                renaming = folder
                            }
                            Button("Delete…", role: .destructive) { deletingFolder = folder }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            if !rules.loadErrors.isEmpty {
                LoadErrorsFooter(errors: rules.loadErrors)
            }
        }
        .overlay {
            if rules.folders.isEmpty {
                VStack(spacing: 8) {
                    Text("No folders").foregroundStyle(.secondary)
                    Button("New Folder") { newFolder() }
                }
            }
        }
    }

    // MARK: Actions

    private func newFolder() {
        guard let folder = rules.createFolder(name: "New Folder") else { return }
        renameText = folder.name
        renaming = folder
    }

    private func newRule(_ kind: RuleKind, in folderID: String? = nil) {
        let folderID = folderID
            ?? router.selectedRuleID.flatMap { rules.folder(ofRule: $0)?.id }
            ?? rules.defaultFolderID()
        guard let folderID else { return }
        let rule = Rule(
            name: kind == .script ? "New script" : "New Map Local",
            kind: kind,
            pattern: "api.example.com/v1/*",
            mapLocal: kind == .mapLocal
                ? MapLocalConfig(status: 200, headers: [RuleHeader(name: "Content-Type", value: "application/json")])
                : nil
        )
        let content = kind == .script ? RuleDrafts.scriptTemplate : "{\n  \"ok\": true\n}\n"
        if let created = rules.createRule(rule, inFolder: folderID, content: content) {
            router.selectedRuleID = created.id
        }
    }
}

// MARK: - Rows

private struct FolderHeader: View {
    let folder: RuleFolder
    let setEnabled: (Bool) -> Void

    var body: some View {
        HStack {
            Text(folder.name)
                .lineLimit(1)
            Spacer()
            Toggle("", isOn: Binding(get: { folder.enabled }, set: { setEnabled($0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .accessibilityLabel("Folder \(folder.name) on")
        }
    }
}

private struct RuleRow: View {
    let rule: Rule
    let folderEnabled: Bool
    let edited: Bool
    let setEnabled: (Bool) -> Void

    private var needsReview: Bool { rule.createdBy == .agent && !rule.enabled }

    var body: some View {
        HStack(spacing: 6) {
            KindBadge(kind: rule.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(rule.name)
                    .lineLimit(1)
                    .foregroundStyle(folderEnabled && rule.enabled ? .primary : .secondary)
                if needsReview {
                    Text("Made by agent — review and enable")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if rule.createdBy == .agent {
                    Text("Made by agent").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if edited {
                Circle().fill(.secondary).frame(width: 6, height: 6)
                    .help("Unsaved changes")
                    .accessibilityLabel("Edited")
            }
            Toggle("", isOn: Binding(get: { rule.enabled }, set: { setEnabled($0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel("Rule \(rule.name) on")
        }
        .help(rule.pattern)
    }
}

struct KindBadge: View {
    let kind: RuleKind

    var body: some View {
        switch kind {
        case .mapLocal: Badge(text: "LOCAL", color: .green)
        case .script: Badge(text: "SCRIPT", color: .purple)
        }
    }
}

private struct LoadErrorsFooter: View {
    let errors: [RuleLoadError]
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Label(errors.count == 1 ? "1 file couldn't be read" : "\(errors.count) files couldn't be read",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .padding(8)
        .popover(isPresented: $showing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(errors, id: \.self) { error in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(error.path).font(.callout.monospaced().weight(.medium))
                            Text(error.message).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
                .textSelection(.enabled)
            }
            .frame(width: 380, height: 240)
        }
    }
}

struct Banner: View {
    let text: String
    let color: Color

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(color)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(color.opacity(0.1))
    }
}

/// Shown before an agent-made rule is turned on: what it matches and what it runs.
private struct AgentRuleConfirmation: View {
    let rule: Rule
    let source: String
    let confirm: () -> Void
    let cancel: () -> Void

    /// URLs written in the script or body: where it may point requests.
    private var urls: [String] {
        let pattern = #"https?://[^\s"'`)<>]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(source.startIndex..., in: source)
        var seen = Set<String>()
        return regex.matches(in: source, range: range).compactMap { match in
            Range(match.range, in: source).map { String(source[$0]) }
        }.filter { seen.insert($0).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Turn on “\(rule.name)”?").font(.title3.bold())
            Text("An agent made this rule. Check what it does before it changes your traffic.")
                .foregroundStyle(.secondary)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text("Kind").foregroundStyle(.secondary)
                    KindBadge(kind: rule.kind)
                }
                GridRow {
                    Text("Matches").foregroundStyle(.secondary)
                    Text("\(rule.method?.uppercased() ?? "Any method") \(rule.pattern)").font(.callout.monospaced()).textSelection(.enabled)
                }
                if let status = rule.mapLocal?.status, rule.kind == .mapLocal {
                    GridRow {
                        Text("Answers").foregroundStyle(.secondary)
                        Text("Status \(status), the request never reaches the server")
                    }
                }
            }
            let urls = self.urls
            if !urls.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("URLs in the \(rule.kind == .script ? "script" : "body") — requests may be sent there:")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    ForEach(urls.prefix(10), id: \.self) { Text($0).font(.callout.monospaced()).textSelection(.enabled) }
                }
            }
            Text(rule.kind == .script ? "Script" : "Body").font(.headline)
            CodeTextView(source.isEmpty ? "(empty)" : source, wrapsLines: false, accessibilityLabel: "Rule content")
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Turn On", action: confirm)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 620, height: 560)
    }
}
