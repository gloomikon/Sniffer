import AppKit
import SnifferCore
import SwiftUI

/// Source list: Capture (all traffic), Favorites (pinned apps and domains), All (apps with their domains, every domain).
/// An AppKit outline view for dense rows and real app icons. The filter field and the "+" (pin a domain)
/// live in a bottom bar under the list, never over its rows.
struct SidebarView: View {
    let store: TrafficStore
    let actions: ExchangeActions
    @Binding var selection: SidebarItem

    @State private var sourceFilter = ""
    @State private var addingPin = false
    @State private var newPin = ""
    @FocusState private var filterFocused: Bool

    private var pins: PinStore { actions.pins }

    var body: some View {
        VStack(spacing: 0) {
            // Only cheap inputs here: the coordinator computes the tree itself, throttled.
            SidebarOutline(
                revision: store.revision,
                pins: pins.hosts,
                pinnedApps: pins.apps,
                query: sourceFilter.trimmingCharacters(in: .whitespaces).lowercased(),
                store: store,
                actions: actions,
                selection: $selection
            )
            Divider()
            bottomBar
        }
        // Unpinned from anywhere: don't leave the list narrowed to a row that is gone.
        .onChange(of: pins.apps) {
            if case .pinnedApp(let name) = selection, !pins.isPinned(app: name) { selection = .all }
        }
        .onChange(of: pins.hosts) {
            if case .pinned(let host) = selection, !pins.isPinned(host) { selection = .all }
        }
        .alert("Pin a domain", isPresented: $addingPin) {
            TextField("api.example.com or *.example.com", text: $newPin)
            Button("Pin") { pins.pin(newPin) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Pinned domains stay under Favorites.")
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 6) {
            Button {
                newPin = ""
                addingPin = true
            } label: {
                Image(systemName: "plus")
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.borderless)
            .help("Pin a domain (api.example.com or *.example.com)")
            .accessibilityLabel("Pin a Domain")

            TextField("Filter (⌥⌘F)", text: $sourceFilter)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($filterFocused)
                .accessibilityLabel("Filter apps and domains")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background {
            Button("Filter Sources") { filterFocused = true }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

}

/// Everything the outline shows. Computed by the outline's coordinator, at most a few times a second.
struct SidebarData: Equatable {
    var total: Int
    var pinned: [SourceCount]
    var pinnedApps: [SourceCount]
    var apps: [SourceCount]
    var domains: [SourceCount]

    init(store: TrafficStore, pins: [String], pinnedApps: [String], query: String) {
        self.pinnedApps = pinnedApps.map { SourceCount(name: $0, count: store.clientCounts[$0] ?? 0) }
        total = store.exchanges.count
        var apps = store.clientCounts
            .map { SourceCount(name: $0.key, count: $0.value) }
            .sorted { clientListName($0.name).localizedStandardCompare(clientListName($1.name)) == .orderedAscending }
        var domains = store.hostCounts.map { SourceCount(name: $0.key, count: $0.value) }.sorted { ($0.name ?? "") < ($1.name ?? "") }
        if !query.isEmpty {
            apps = apps.filter { clientListName($0.name).lowercased().contains(query) }
            domains = domains.filter { ($0.name ?? "").contains(query) }
        }
        self.apps = apps
        self.domains = domains
        pinned = pins.map { pattern in
            let match = PinPattern(pattern)
            return SourceCount(name: pattern, count: store.hostCounts.reduce(0) { match.matches($1.key) ? $0 + $1.value : $0 })
        }
    }
}

/// `DecodePolicy.matches` with the pattern normalized once: it runs against every host for every pin.
nonisolated struct PinPattern {
    private let exact: String
    private let suffix: String?
    private let any: Bool

    init(_ pattern: String) {
        let pattern = pattern.lowercased().trimmingCharacters(in: .whitespaces)
        any = pattern == "*"
        if pattern.hasPrefix("*.") {
            exact = String(pattern.dropFirst(2))
            suffix = "." + exact
        } else {
            exact = pattern
            suffix = nil
        }
    }

    /// `host` must be lowercased already (the store's host keys are).
    func matches(_ host: String) -> Bool {
        any || host == exact || (suffix.map { host.hasSuffix($0) } ?? false)
    }
}

/// One outline row. Kept by id across reloads so the outline view keeps expansion and selection.
final class SidebarNode: NSObject {
    enum Kind {
        case group
        case item(SidebarItem)
        /// "Pinned", "Apps", "Domains": expandable, not selectable.
        case folder
        case app(String?)
    }

    let id: String
    var kind: Kind
    var title = ""
    var count: Int?
    var symbol: String?
    var client: Client?
    var children: [SidebarNode] = []

    init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    var item: SidebarItem? {
        switch kind {
        case .item(let item): item
        case .app(let name): .client(name)
        default: nil
        }
    }

    var isExpandable: Bool {
        switch kind {
        case .group, .folder, .app: true
        case .item: false
        }
    }
}

struct SidebarOutline: NSViewRepresentable {
    let revision: Int
    let pins: [String]
    let pinnedApps: [String]
    let query: String
    let store: TrafficStore
    let actions: ExchangeActions
    @Binding var selection: SidebarItem

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = NSOutlineView()
        outline.style = .sourceList
        outline.headerView = nil
        outline.rowSizeStyle = .custom
        outline.rowHeight = 24
        outline.indentationPerLevel = 14
        outline.floatsGroupRows = false
        outline.backgroundColor = .clear
        outline.allowsEmptySelection = true
        outline.setAccessibilityLabel("Sources")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("source"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.outline = outline
        context.coordinator.rebuild(SidebarData(store: store, pins: pins, pinnedApps: pinnedApps, query: query))
        context.coordinator.restoreExpansion()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.schedule(self)
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var parent: SidebarOutline
        weak var outline: NSOutlineView?
        private var nodes: [String: SidebarNode] = [:]
        private var roots: [SidebarNode] = []
        private var scheduled = false
        private var lastData: SidebarData?
        private var syncing = false
        private var clients: [String: Client] = [:]

        private static let expandedKey = "sidebar.expanded"
        private static let defaultExpanded: Set<String> = ["group.capture", "group.favorites", "group.all", "folder.pinned", "folder.apps"]

        init(_ parent: SidebarOutline) {
            self.parent = parent
        }

        private var expandedIDs: Set<String> {
            get { UserDefaults.standard.stringArray(forKey: Self.expandedKey).map(Set.init) ?? Self.defaultExpanded }
            set { UserDefaults.standard.set(Array(newValue), forKey: Self.expandedKey) }
        }

        /// Traffic changes are coalesced to about four refreshes a second; selection, pins and the filter
        /// text apply on the next run-loop turn.
        func schedule(_ view: SidebarOutline) {
            let onlyTraffic = view.pins == parent.pins && view.pinnedApps == parent.pinnedApps && view.query == parent.query && view.selection == parent.selection
            parent = view
            guard !scheduled else { return }
            scheduled = true
            let delay: TimeInterval = onlyTraffic ? 0.25 : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.refresh()
            }
        }

        private func refresh() {
            guard let outline else { return }
            let data = SidebarData(store: parent.store, pins: parent.pins, pinnedApps: parent.pinnedApps, query: parent.query)
            if data != lastData {
                let before = structure
                rebuild(data)
                syncing = true
                if structure == before {
                    // Same rows, new counts: redraw only what is on screen.
                    let visible = outline.rows(in: outline.visibleRect)
                    if visible.length > 0 {
                        outline.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<NSMaxRange(visible)), columnIndexes: [0])
                    }
                } else {
                    outline.reloadData()
                    restoreExpansion()
                }
                syncing = false
            }
            syncSelection()
        }

        /// Row ids in tree order; equal before and after a rebuild means only counts changed.
        private var structure: [String] {
            var ids: [String] = []
            func walk(_ list: [SidebarNode]) {
                for node in list {
                    ids.append(node.id)
                    walk(node.children)
                }
            }
            walk(roots)
            return ids
        }

        // MARK: Tree

        private func node(_ id: String, _ kind: SidebarNode.Kind) -> SidebarNode {
            if let existing = nodes[id] {
                existing.kind = kind
                return existing
            }
            let created = SidebarNode(id: id, kind: kind)
            nodes[id] = created
            return created
        }

        func rebuild(_ data: SidebarData) {
            lastData = data
            var used = Set<String>()
            func make(_ id: String, _ kind: SidebarNode.Kind, _ title: String, symbol: String? = nil, count: Int? = nil) -> SidebarNode {
                let item = node(id, kind)
                item.title = title
                item.symbol = symbol
                item.count = count
                item.client = nil
                item.children = []
                used.insert(id)
                return item
            }

            let capture = make("group.capture", .group, "Capture")
            capture.children = [make("all", .item(.all), "All Traffic", symbol: "chart.bar.xaxis", count: data.total)]

            let favorites = make("group.favorites", .group, "Favorites")
            let pinned = make("folder.pinned", .folder, "Pinned", symbol: "pin", count: data.pinned.isEmpty && data.pinnedApps.isEmpty ? nil : data.pinned.count + data.pinnedApps.count)
            pinned.children = data.pinnedApps.map { app in
                let name = app.name ?? ""
                let row = make("pinapp." + name, .item(.pinnedApp(name)), clientListName(name), count: app.count)
                // No traffic yet: nothing to look through for the icon.
                row.client = app.count > 0 ? client(named: name) : nil
                return row
            } + data.pinned.map { pin in
                make("pin." + (pin.name ?? ""), .item(.pinned(pin.name ?? "")), pin.name ?? "", symbol: "globe", count: pin.count)
            }
            favorites.children = [pinned]

            let all = make("group.all", .group, "All")
            let apps = make("folder.apps", .folder, "Apps", symbol: "square.stack.3d.up", count: data.apps.count)
            let expanded = expandedIDs
            apps.children = data.apps.map { app in
                let id = "app." + (app.name ?? "")
                let row = make(id, .app(app.name), clientListName(app.name), count: app.count)
                row.client = client(named: app.name)
                if expanded.contains(id) {
                    row.children = hosts(of: app.name).map { host in
                        make(id + "|" + host.name!, .item(.clientHost(app.name, host.name!)), host.name!, symbol: "globe", count: host.count)
                    }
                }
                return row
            }
            let domains = make("folder.domains", .folder, "Domains", symbol: "globe", count: data.domains.count)
            if expanded.contains("folder.domains") {
                domains.children = data.domains.map { host in
                    make("host." + (host.name ?? ""), .item(.host(host.name ?? "")), host.name ?? "", symbol: "globe", count: host.count)
                }
            }
            all.children = [apps, domains]
            roots = [capture, favorites, all]
            nodes = nodes.filter { used.contains($0.key) }
        }

        /// Domains of one app with counts; only computed for expanded apps.
        private func hosts(of client: String?) -> [SourceCount] {
            var counts: [String: Int] = [:]
            for meta in parent.store.meta where meta.client == client {
                counts[meta.host, default: 0] += 1
            }
            return counts.map { SourceCount(name: $0.key, count: $0.value) }.sorted { ($0.name ?? "") < ($1.name ?? "") }
        }

        private func client(named name: String?) -> Client? {
            guard let name else { return nil }
            if let known = clients[name] { return known }
            let found = parent.store.exchanges.last { $0.client?.displayName == name }?.client
            if let found { clients[name] = found }
            return found
        }

        func restoreExpansion() {
            guard let outline else { return }
            let expanded = expandedIDs
            func walk(_ list: [SidebarNode]) {
                for node in list where node.isExpandable {
                    if expanded.contains(node.id) {
                        outline.expandItem(node)
                        walk(node.children)
                    } else {
                        outline.collapseItem(node)
                    }
                }
            }
            walk(roots)
        }

        private func syncSelection() {
            guard let outline else { return }
            let wanted = parent.selection
            let current = (outline.item(atRow: outline.selectedRow) as? SidebarNode)?.item
            guard current != wanted else { return }
            syncing = true
            defer { syncing = false }
            for row in 0..<outline.numberOfRows {
                if (outline.item(atRow: row) as? SidebarNode)?.item == wanted {
                    outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    return
                }
            }
            outline.deselectAll(nil)
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let node = item as? SidebarNode else { return roots.count }
            return node.children.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let node = item as? SidebarNode else { return roots[index] }
            return node.children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? SidebarNode else { return false }
            switch node.kind {
            case .app: return true
            // Domains builds its rows only while open; Pinned shows a disclosure only when something is pinned.
            case .folder: return node.id != "folder.pinned" || !node.children.isEmpty
            case .group: return !node.children.isEmpty
            case .item: return false
            }
        }

        func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
            if case .group = (item as? SidebarNode)?.kind { return true }
            return false
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            (item as? SidebarNode)?.item != nil
        }

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            if case .group = (item as? SidebarNode)?.kind { return 22 }
            return 24
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !syncing, let outline else { return }
            guard let item = (outline.item(atRow: outline.selectedRow) as? SidebarNode)?.item else { return }
            guard item != parent.selection else { return }
            let binding = parent.$selection
            DispatchQueue.main.async { binding.wrappedValue = item }
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !syncing, let node = notification.userInfo?["NSObject"] as? SidebarNode else { return }
            expandedIDs.insert(node.id)
            // Apps and Domains build their children only while open.
            if node.children.isEmpty, case .app = node.kind { reloadExpanded(node) }
            if node.id == "folder.domains" { reloadExpanded(node) }
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard !syncing, let node = notification.userInfo?["NSObject"] as? SidebarNode else { return }
            expandedIDs.remove(node.id)
            // The selected row was inside: move the selection to the collapsed row so the list
            // isn't left narrowed to something no longer highlighted.
            if contains(node.children, parent.selection) {
                let binding = parent.$selection
                let item = node.item ?? .all
                DispatchQueue.main.async { binding.wrappedValue = item }
            }
        }

        private func contains(_ list: [SidebarNode], _ item: SidebarItem) -> Bool {
            list.contains { $0.item == item || contains($0.children, item) }
        }

        private func reloadExpanded(_ node: SidebarNode) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let outline = self.outline else { return }
                self.rebuild(SidebarData(store: self.parent.store, pins: self.parent.pins, pinnedApps: self.parent.pinnedApps, query: self.parent.query))
                self.syncing = true
                outline.reloadData()
                self.restoreExpansion()
                self.syncing = false
                self.syncSelection()
            }
        }

        // MARK: Cells

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? SidebarNode else { return nil }
            if case .group = node.kind {
                let id = NSUserInterfaceItemIdentifier("group")
                let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? GroupCell(identifier: id)
                cell.textField?.stringValue = node.title
                return cell
            }
            let id = NSUserInterfaceItemIdentifier("row")
            let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? SourceCell ?? SourceCell(identifier: id)
            cell.textField?.stringValue = node.title
            cell.countLabel.stringValue = node.count.map(String.init) ?? ""
            let isApp = switch node.kind {
            case .app, .item(.pinnedApp): true
            default: false
            }
            if isApp {
                cell.imageView?.image = AppIcons.icon(for: node.client)
                cell.imageView?.contentTintColor = nil
                cell.toolTip = node.client?.executablePath ?? node.title
            } else {
                let image = node.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                cell.imageView?.image = image
                cell.imageView?.contentTintColor = .secondaryLabelColor
                cell.toolTip = node.title
            }
            return cell
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outline, let node = outline.item(atRow: outline.clickedRow) as? SidebarNode else { return }
            let actions = parent.actions
            switch node.kind {
            case .app(let name):
                if let name {
                    let pins = actions.pins
                    menu.addItem(ClosureMenuItem("\(pins.isPinned(app: name) ? "Unpin" : "Pin") \(clientListName(name))") { pins.toggle(app: name) })
                }
                if let client = node.client {
                    if actions.isDecoding(app: client) {
                        menu.addItem(ClosureMenuItem("Disable SSL Proxying for All Domains of \(client.listName)") { actions.stopDecoding(app: client) })
                    } else {
                        menu.addItem(ClosureMenuItem("Enable SSL Proxying for All Domains of \(client.listName)") { actions.decode(app: client) })
                    }
                } else if let name {
                    menu.addItem(ClosureMenuItem("Enable SSL Proxying for Seen Domains of \(name)",
                                                 enabled: !actions.undecodedHosts(of: name).isEmpty) { actions.decodeAll(from: name) })
                }
            case .item(.pinnedApp(let name)):
                menu.addItem(ClosureMenuItem("Unpin \(clientListName(name))") {
                    if actions.pins.isPinned(app: name) { actions.pins.toggle(app: name) }
                })
            case .item(.pinned(let host)):
                menu.addItem(ClosureMenuItem("Unpin \(host)") {
                    actions.pins.unpin(host)
                })
            case .item(.host(let host)), .item(.clientHost(_, let host)):
                let pins = actions.pins
                menu.addItem(ClosureMenuItem(pins.isPinned(host) ? "Unpin \(host)" : "Pin \(host)") { pins.toggle(host) })
                if actions.isDecodedByList(host) {
                    menu.addItem(ClosureMenuItem("Disable SSL Proxying for \(host)") { actions.stopDecoding(host: host) })
                } else if actions.canDecode(host) {
                    menu.addItem(ClosureMenuItem("Enable SSL Proxying for \(host)") { actions.decode(host: host) })
                }
            default:
                break
            }
        }
    }
}

/// Section title row: "Capture", "Favorites", "All".
private final class GroupCell: NSTableCellView {
    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Icon, title, and a right-aligned secondary count.
private final class SourceCell: NSTableCellView {
    let countLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        for view in [icon, label, countLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        imageView = icon
        textField = label
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 6),
            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
