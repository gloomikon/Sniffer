import AppKit
import SnifferRules
import SwiftUI
import UniformTypeIdentifiers

/// Rules: folders and rules on the left, the editor on the right, rule logs at the bottom.
/// Works like Proxyman's tool windows (Map Local, Map Remote, Block List, Scripting) in one
/// window: the quick filter at the top of the sidebar picks the kind.
struct RulesWindow: View {
    let model: AppModel
    @Environment(AppRouter.self) private var router
    @Environment(\.openWindow) private var openWindow

    @State private var renaming: RuleFolder?
    @State private var renameText = ""
    @State private var deletingFolder: RuleFolder?
    @State private var deletingRule: Rule?
    /// An agent-made rule waiting for the owner to confirm turning it on.
    @State private var confirmingAgentRule: Rule?
    /// Imported rules being reviewed before they may run.
    @State private var reviewing: ReviewRequest?
    @State private var exporting: RuleFolder?
    @State private var checkboxes = CheckboxColumn()
    @AppStorage("rulesLogSplit") private var logSplit = 0.75
    /// Width of the whole split view; the sidebar may take all of it except room for the editor.
    @State private var splitWidth: CGFloat = 1100

    /// The editor keeps at least this much width, so a wide sidebar never pushes it out of a narrow window.
    private static let minDetailWidth: CGFloat = 320
    private var sidebarMaxWidth: CGFloat { max(320, splitWidth - Self.minDetailWidth) }

    private var rules: RulesController { model.rules }
    private var nav: RulesNavigation { RulesNavigation.shared }

    struct ReviewRequest: Identifiable {
        let id = UUID()
        let title: String
        let rules: [Rule]
    }

    var body: some View {
        @Bindable var router = router
        @Bindable var nav = nav
        NavigationSplitView {
            sidebar(selection: $router.selectedRuleID)
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: sidebarMaxWidth)
        } detail: {
            // Not VSplitView: it passes the editor's minimum width on to the window, which then pushes the
            // sidebar off the left edge when the window is narrow.
            ResizableSplit(axis: .vertical, fraction: $logSplit, minFirst: 300, minSecond: 100) {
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
                        emptyDetail
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } second: {
                RuleLogsView(rules: rules, selectedRuleID: router.selectedRuleID)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { splitWidth = $0 }
        .searchable(text: $nav.searchText, placement: .sidebar, prompt: "Filter rules")
        .navigationTitle(nav.kindFilter.map(Self.windowTitle) ?? "Rules")
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .onAppear {
            nav.rulesWindowVisible = true
            nav.register(openWindow)
        }
        .onDisappear { nav.rulesWindowVisible = false }
        .sheet(item: $nav.pendingImport) { request in
            ArchiveImportFlow(request: request, rules: rules) { folder in
                nav.pendingImport = nil
                nav.searchText = ""
                if let first = folder.flatMap({ f in rules.folders.first { $0.id == f.id } })?.rules.first {
                    nav.kindFilter = nil
                    router.selectedRuleID = first.id
                }
            }
        }
        .sheet(item: $reviewing) { request in
            ImportReviewView(title: request.title, rules: request.rules, controller: rules) { reviewing = nil }
        }
        .sheet(item: $exporting) { folder in
            ExportFolderSheet(folder: folder, rules: rules) { exporting = nil }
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
                if let folder = deletingFolder {
                    if let id = router.selectedRuleID, folder.rules.contains(where: { $0.id == id }) { router.selectedRuleID = nil }
                    rules.deleteFolder(folder)
                }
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

    static func windowTitle(_ kind: RuleKind) -> String {
        switch kind {
        case .mapLocal: "Map Local"
        case .mapRemote: "Map Remote"
        case .block: "Block List"
        case .script: "Scripting"
        }
    }

    private var subtitle: String {
        let on = rules.enabledRuleCount
        let folders = rules.folders.filter { $0.enabled && $0.rules.contains { $0.enabled && !$0.needsReview } }.count
        var text = on == 0 ? "No active rules" : "\(on) active in \(folders) \(folders == 1 ? "folder" : "folders")"
        let review = rules.rulesNeedingReview
        if review > 0 { text += " · \(review) to review" }
        return text
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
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
                RulesMenu.importRules(model: model, openWindow: openWindow)
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .help("Import a .snifferrules file")
        }
        ToolbarItem {
            Button {
                exporting = selectedFolder
            } label: {
                Label("Export Folder…", systemImage: "square.and.arrow.up")
            }
            .help(selectedFolder.map { "Export “\($0.name)” as a .snifferrules file" } ?? "Select a rule to export its folder")
            .disabled(selectedFolder?.rules.isEmpty ?? true)
        }
        ToolbarItem {
            Button {
                if let url = rules.rootURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } label: {
                Label("Reveal in Finder", systemImage: "arrow.up.forward.app")
            }
            .help("Show the rules folder in Finder")
            .disabled(rules.rootURL == nil)
        }
    }

    private var selectedFolder: RuleFolder? {
        router.selectedRuleID.flatMap { rules.folder(ofRule: $0) } ?? (rules.folders.count == 1 ? rules.folders.first : nil)
    }

    private var newRuleMenu: some View {
        Menu {
            ForEach(RuleKind.allCases, id: \.self) { kind in
                Button("\(kind.title) Rule") { newRule(kind) }
            }
        } label: {
            Label("New Rule", systemImage: "plus")
        } primaryAction: {
            newRule(nav.kindFilter ?? .mapLocal)
        }
        .keyboardShortcut("n", modifiers: .command)
        .help("New rule (click), or choose a kind")
        .fixedSize()
    }

    @ViewBuilder
    private var emptyDetail: some View {
        ContentUnavailableView {
            Label(rules.folders.isEmpty ? "No rules yet" : "No rule selected", systemImage: icon(nav.kindFilter))
        } description: {
            Text(Self.explanation(nav.kindFilter))
        } actions: {
            HStack {
                newRuleMenu
                Button("Import…") { RulesMenu.importRules(model: model, openWindow: openWindow) }
            }
        }
    }

    static func explanation(_ kind: RuleKind?) -> String {
        switch kind {
        case .mapLocal: "Map Local answers matching requests from a local file: status, headers and body. The request never reaches the server."
        case .mapRemote: "Map Remote sends matching requests to another server, e.g. production to localhost, keeping the path and query."
        case .block: "Block List answers matching requests with 403 or drops the connection, without contacting the server."
        case .script: "Scripts change requests and responses with JavaScript, or answer them, with state kept between requests."
        case nil: "Group rules for a feature in a folder: Map Local, Map Remote, Block and Script rules. Export the folder to share it; right-click a request in the main window to start from real traffic."
        }
    }

    private func icon(_ kind: RuleKind?) -> String {
        switch kind {
        case .mapLocal: "doc.badge.arrow.up"
        case .mapRemote: "arrow.triangle.branch"
        case .block: "nosign"
        case .script: "curlybraces"
        case nil: "wand.and.stars"
        }
    }

    // MARK: Sidebar

    private var isFiltering: Bool {
        nav.kindFilter != nil || !nav.searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func visibleRules(_ folder: RuleFolder) -> [Rule] {
        let query = nav.searchText.trimmingCharacters(in: .whitespaces)
        let folderMatches = !query.isEmpty && folder.name.localizedCaseInsensitiveContains(query)
        return folder.rules.filter { rule in
            if let kind = nav.kindFilter, rule.kind != kind { return false }
            guard !query.isEmpty, !folderMatches else { return true }
            return rule.name.localizedCaseInsensitiveContains(query)
                || rule.pattern.localizedCaseInsensitiveContains(query)
                || (rule.method?.localizedCaseInsensitiveContains(query) ?? false)
                || (rule.mapRemote?.destination.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func sidebar(selection: Binding<String?>) -> some View {
        @Bindable var nav = nav
        return VStack(spacing: 0) {
            Picker("Kind", selection: $nav.kindFilter) {
                Text("All").tag(RuleKind?.none)
                Text("Local").tag(RuleKind?.some(.mapLocal))
                Text("Remote").tag(RuleKind?.some(.mapRemote))
                Text("Block").tag(RuleKind?.some(.block))
                Text("Script").tag(RuleKind?.some(.script))
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .help("Show one kind of rule")

            List(selection: selection) {
                ForEach(rules.folders) { folder in
                    let visible = visibleRules(folder)
                    if !isFiltering || !visible.isEmpty {
                        folderSection(folder, visible: visible)
                    }
                }
            }
            .listStyle(.sidebar)
            .overlay { sidebarOverlay }
            .onKeyPress(.space, phases: .down) { _ in toggleSelectedRule() }
            .onDeleteCommand {
                if let id = router.selectedRuleID, let rule = rules.rule(id: id) { deletingRule = rule }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !rules.loadErrors.isEmpty {
                LoadErrorsFooter(errors: rules.loadErrors)
            }
        }
    }

    @ViewBuilder
    private var sidebarOverlay: some View {
        if rules.folders.isEmpty {
            VStack(spacing: 8) {
                Text("No folders").foregroundStyle(.secondary)
                Button("New Folder") { newFolder() }
                Button("Import…") { RulesMenu.importRules(model: model, openWindow: openWindow) }
            }
        } else if isFiltering, !rules.folders.contains(where: { !visibleRules($0).isEmpty }) {
            Text(nav.searchText.isEmpty ? "No \(nav.kindFilter?.title ?? "") rules" : "No matching rules")
                .foregroundStyle(.secondary)
        }
    }

    private func folderSection(_ folder: RuleFolder, visible: [Rule]) -> some View {
        Section {
            ForEach(visible) { rule in
                RuleRow(rule: rule, folderEnabled: folder.enabled, edited: router.editedRuleID == rule.id, checkboxes: checkboxes) { setEnabled(rule, $0) }
                    .tag(Optional(rule.id))
                    .itemProvider { NSItemProvider(object: RuleDrag.payload(rule.id) as NSString) }
                    .contextMenu { ruleMenu(rule, in: folder) }
            }
            .onMove(perform: isFiltering ? nil : { from, to in
                var ids = folder.rules.map(\.id)
                ids.move(fromOffsets: from, toOffset: to)
                rules.reorderRules(inFolder: folder.id, ids)
            })
            .onInsert(of: [.plainText]) { index, providers in
                // A rule dropped here from another folder (same-folder drags go through onMove).
                let fullIndex = index < visible.count
                    ? folder.rules.firstIndex { $0.id == visible[index].id }
                    : visible.last.flatMap { last in folder.rules.firstIndex { $0.id == last.id }.map { $0 + 1 } }
                RuleDrag.load(providers) { id in rules.moveRule(id: id, toFolder: folder.id, at: fullIndex) }
            }
            if folder.rules.isEmpty {
                Text("No rules: right-click the folder to add one, or drag rules here").font(.caption).foregroundStyle(.tertiary)
            }
        } header: {
            FolderHeader(folder: folder, checkboxes: checkboxes, review: { reviewFolder(folder) }) { rules.setFolderEnabled(folder, $0) }
                .dropDestination(for: String.self) { items, _ in
                    let ids = items.compactMap(RuleDrag.ruleID)
                    for id in ids { rules.moveRule(id: id, toFolder: folder.id, at: nil) }
                    return !ids.isEmpty
                }
                .contextMenu { folderMenu(folder) }
        }
    }

    @ViewBuilder
    private func ruleMenu(_ rule: Rule, in folder: RuleFolder) -> some View {
        let on = rule.enabled && !rule.needsReview
        Button(on ? "Turn Off" : (rule.needsReview || rule.createdBy == .agent ? "Turn On…" : "Turn On")) { setEnabled(rule, !on) }
        Button("Duplicate") {
            if let copy = rules.duplicateRule(rule) { router.selectedRuleID = copy.id }
        }
        if rules.folders.count > 1 {
            Menu("Move to") {
                ForEach(rules.folders.filter { $0.id != folder.id }) { target in
                    Button(target.name) { rules.moveRule(id: rule.id, toFolder: target.id, at: nil) }
                }
            }
        }
        if let url = rules.contentURL(of: rule) {
            Divider()
            Button("Open \(rule.kind == .script ? "Script" : "Body") in Editor") { NSWorkspace.shared.open(url) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
        Button("Delete…", role: .destructive) { deletingRule = rule }
    }

    @ViewBuilder
    private func folderMenu(_ folder: RuleFolder) -> some View {
        ForEach(RuleKind.allCases, id: \.self) { kind in
            Button("New \(kind.title) Rule") { newRule(kind, in: folder.id) }
        }
        Divider()
        if !folder.rulesNeedingReview.isEmpty {
            Button("Review Imported Rules…") { reviewFolder(folder) }
        }
        Button("Export…") { exporting = folder }
            .disabled(folder.rules.isEmpty)
        Button("Rename…") {
            renameText = folder.name
            renaming = folder
        }
        Button("Move Up") { rules.moveFolder(folder, by: -1) }
            .disabled(rules.folders.first?.id == folder.id)
        Button("Move Down") { rules.moveFolder(folder, by: 1) }
            .disabled(rules.folders.last?.id == folder.id)
        if let url = rules.store?.directoryURL(ofFolder: folder.id) {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
        Button("Delete…", role: .destructive) { deletingFolder = folder }
    }

    // MARK: Actions

    /// Agent-made rules are turned on only after the owner has seen what they do; imported rules
    /// go through the import review.
    private func setEnabled(_ rule: Rule, _ enabled: Bool) {
        if enabled, rule.needsReview {
            reviewing = ReviewRequest(title: "Turn on “\(rule.name)”?", rules: [rule])
        } else if enabled, rule.createdBy == .agent {
            confirmingAgentRule = rule
        } else {
            rules.setRuleEnabled(rule, enabled)
        }
    }

    /// Space in the list. A rule hidden by the filter is left alone.
    private func toggleSelectedRule() -> KeyPress.Result {
        guard let id = router.selectedRuleID, let folder = rules.folder(ofRule: id),
              let rule = visibleRules(folder).first(where: { $0.id == id }) else { return .ignored }
        setEnabled(rule, !(rule.enabled && !rule.needsReview))
        return .handled
    }

    private func reviewFolder(_ folder: RuleFolder) {
        let pending = folder.rulesNeedingReview
        guard !pending.isEmpty else { return }
        reviewing = ReviewRequest(title: "Turn on rules from “\(folder.name)”?", rules: pending)
    }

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
        let (rule, content) = RuleDrafts.blank(kind)
        if let created = rules.createRule(rule, inFolder: folderID, content: content) {
            if let filter = nav.kindFilter, filter != kind { nav.kindFilter = kind }
            router.selectedRuleID = created.id
        }
    }
}

/// Drag payload for moving rules between folders: plain text with a prefix, so stray text drops are ignored.
enum RuleDrag {
    nonisolated private static let prefix = "sniffer-rule:"

    nonisolated static func payload(_ id: String) -> String { prefix + id }

    nonisolated static func ruleID(_ text: String) -> String? {
        text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : nil
    }

    static func load(_ providers: [NSItemProvider], perform: @escaping @MainActor (String) -> Void) {
        for provider in providers where provider.canLoadObject(ofClass: NSString.self) {
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                guard let text = object as? String, let id = ruleID(text) else { return }
                Task { @MainActor in perform(id) }
            }
        }
    }
}

// MARK: - Rows

/// Lines the folder checkboxes up with the rule checkboxes. A sidebar list indents headers and rows
/// differently, and by how much depends on the macOS version, so both are measured.
@Observable
private final class CheckboxColumn {
    private var headerX: CGFloat?
    private var rowX: CGFloat?

    /// How far to push a folder header right.
    var headerInset: CGFloat {
        guard let headerX, let rowX else { return 0 }
        return min(max(rowX - headerX, 0), 24)
    }

    func measuredHeader(_ x: CGFloat) { if headerX != x { headerX = x } }
    func measuredRow(_ x: CGFloat) { if rowX != x { rowX = x } }
}

private extension VerticalAlignment {
    /// The middle of a rule's name line, where its checkbox goes.
    enum RuleName: AlignmentID {
        nonisolated static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }
    static let ruleName = VerticalAlignment(RuleName.self)
}

private struct FolderHeader: View {
    let folder: RuleFolder
    let checkboxes: CheckboxColumn
    let review: () -> Void
    let setEnabled: (Bool) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Toggle(isOn: Binding(get: { folder.enabled }, set: { setEnabled($0) })) {
                Text(folder.name).lineLimit(1)
            }
            .toggleStyle(.checkbox)
            .foregroundStyle(folder.enabled ? .secondary : .tertiary)
            .help(folder.enabled ? "Folder on: its checked rules run" : "Folder off: none of its rules run")
            .accessibilityLabel("Folder \(folder.name)")
            Spacer(minLength: 4)
            let pending = folder.rulesNeedingReview.count
            if pending > 0 {
                Button("Review \(pending)", action: review)
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("\(pending) imported \(pending == 1 ? "rule waits" : "rules wait") for review before they can run")
                    .accessibilityLabel("Review \(pending) imported \(pending == 1 ? "rule" : "rules")")
            }
        }
        .padding(.leading, checkboxes.headerInset)
        .padding(.trailing, 8)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { checkboxes.measuredHeader($0) }
    }
}

private struct RuleRow: View {
    let rule: Rule
    let folderEnabled: Bool
    let edited: Bool
    let checkboxes: CheckboxColumn
    let setEnabled: (Bool) -> Void

    private var checked: Bool { rule.enabled && !rule.needsReview }

    private var help: String {
        [folderEnabled ? nil : "Folder off: this rule doesn't run", RuleText.match(rule), RuleText.target(rule)]
            .compactMap(\.self).joined(separator: "\n")
    }

    var body: some View {
        HStack(alignment: .ruleName, spacing: 6) {
            Toggle("", isOn: Binding(get: { checked }, set: { setEnabled($0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel("Rule \(rule.name)")
                .accessibilityHint(folderEnabled ? "" : "The folder is off, so this rule doesn't run")
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { checkboxes.measuredRow($0) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    KindBadge(kind: rule.kind)
                    Text(rule.name)
                        .lineLimit(1)
                        .foregroundStyle(checked ? .primary : .secondary)
                    if rule.needsReview {
                        Badge(text: "IMPORTED", color: .orange)
                            .help("Imported from \(rule.imported?.source ?? "an archive"): review it before it can run")
                    } else if rule.createdBy == .agent {
                        Badge(text: rule.enabled ? "AGENT" : "AGENT · REVIEW", color: .orange)
                    }
                }
                .alignmentGuide(.ruleName) { $0[VerticalAlignment.center] }
                HStack(spacing: 4) {
                    if let method = rule.method, !method.isEmpty, method != "*" {
                        Text(method.uppercased()).fontWeight(.semibold)
                    }
                    Text(rule.pattern).truncationMode(.middle)
                }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if let destination = rule.mapRemote?.destination, rule.kind == .mapRemote {
                    Text("→ \(destination)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if edited {
                Circle().fill(.secondary).frame(width: 6, height: 6)
                    .help("Unsaved changes")
                    .accessibilityLabel("Edited")
            }
        }
        // Folder off: the rules keep their checkmarks, but grey, since none of them run.
        .grayscale(folderEnabled ? 0 : 1)
        .opacity(folderEnabled ? 1 : 0.55)
        .help(help)
    }
}

struct KindBadge: View {
    let kind: RuleKind

    var body: some View {
        switch kind {
        case .mapLocal: Badge(text: "LOCAL", color: .green)
        case .mapRemote: Badge(text: "REMOTE", color: .blue)
        case .block: Badge(text: "BLOCK", color: .red)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Turn on “\(rule.name)”?").font(.title3.bold())
                .fixedSize(horizontal: false, vertical: true)
            Text("An agent made this rule. Check what it does before it changes your traffic.")
                .foregroundStyle(.secondary)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text("Kind").foregroundStyle(.secondary)
                    KindBadge(kind: rule.kind)
                }
                GridRow {
                    Text("Matches").foregroundStyle(.secondary)
                    Text(RuleText.match(rule)).font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let target = RuleText.target(rule) {
                    GridRow {
                        Text("Does").foregroundStyle(.secondary)
                        Text(target).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            RuleURLList(urls: RuleText.urls(in: source), place: rule.kind == .script ? "script" : "body")
            Text(rule.kind == .script ? "Script" : "Body").font(.headline)
            CodeTextView(source.isEmpty ? "(empty)" : source, wrapsLines: false,
                         language: rule.kind == .script ? .javascript : SyntaxLanguage.guessJSON(source),
                         accessibilityLabel: "Rule content")
                .frame(minHeight: 180)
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
        .frame(minWidth: 620, idealWidth: 680, maxWidth: 1000, minHeight: 600, idealHeight: 660, maxHeight: 1000)
    }
}
