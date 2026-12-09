import AppKit
import SnifferCore
import SwiftUI

/// The request list: an NSTableView, because it stays smooth with tens of thousands of rows that update
/// ten times a second. Only visible cells are built; reloads keep the selection and follow the tail.
/// Columns: state dot, #, URL, Client, Method, Status, Time, Duration, Request, Response, SSL, Edited, Comment.
struct ExchangeTableView: NSViewRepresentable {
    let rows: [Exchange]
    /// Parallel to `rows`: arrival positions (ascending) and content stamps, for incremental updates.
    let positions: [Int]
    let stamps: [Int]
    let generation: Int
    /// Select the newest request whenever one arrives.
    let autoSelect: Bool
    /// The request that arrived last in the store (unfiltered) and its arrival position, for Auto Select.
    let storeNewestID: Int
    let storeNewestPosition: Int
    @Binding var selection: Exchange.ID?
    let actions: ExchangeActions

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = ExchangeNSTableView()
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.gridStyleMask = []
        // Only URL has the autoresizing mask, so it alone absorbs width changes and the table always fills.
        table.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.setAccessibilityLabel("Requests")
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.width = column.width
            tableColumn.minWidth = column.minWidth
            if column == .state { tableColumn.maxWidth = 16 }
            tableColumn.headerCell.alignment = column.headerAlignment
            tableColumn.resizingMask = column == .url ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            tableColumn.headerToolTip = column.help
            if column.isSortable {
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            }
            table.addTableColumn(tableColumn)
        }
        table.autosaveName = "ExchangeTable.v4"
        table.autosaveTableColumns = true
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        let headerMenu = NSMenu()
        headerMenu.delegate = context.coordinator
        table.headerView?.menu = headerMenu
        context.coordinator.headerMenu = headerMenu
        table.copyHandler = { [weak coordinator = context.coordinator] in coordinator?.copySelectedURL() }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.table = table
        context.coordinator.applyColumnVisibility()
        context.coordinator.apply(self, force: true)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        // Never reload inside an AppKit callback that triggered this SwiftUI update (reentrancy warning).
        context.coordinator.scheduleApply(self)
    }

    enum Column: String, CaseIterable {
        case state, id, url, client, method, status, time, duration, request, response, ssl, edited, comment

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

        var title: String {
            switch self {
            case .state: ""
            case .id: "#"
            case .url: "URL"
            case .client: "Client"
            case .method: "Method"
            case .status: "Status"
            case .time: "Time"
            case .duration: "Duration"
            case .request: "Request"
            case .response: "Response"
            case .ssl: "SSL"
            case .edited: "Edited"
            case .comment: "Comment"
            }
        }

        /// Header menu name (the state column has no title).
        var menuTitle: String { self == .state ? "State" : title }

        var help: String? {
            switch self {
            case .state: "Green: done. Orange: in progress. Red: failed."
            case .request: "Request body size (bytes sent for encrypted tunnels)"
            case .response: "Response body size (bytes received for encrypted tunnels)"
            case .ssl: "HTTPS decoded by Sniffer"
            case .edited: "Rules that changed or answered the request"
            default: nil
            }
        }

        var width: CGFloat {
            switch self {
            case .state: 12
            case .id: 34
            case .url: 420
            case .client: 130
            case .method: 74
            case .status: 62
            case .time: 102
            case .duration: 64
            case .request: 78
            case .response: 78
            case .ssl: 34
            case .edited: 70
            case .comment: 80
            }
        }

        var minWidth: CGFloat {
            switch self {
            case .state: 12
            case .id, .ssl: 24
            // URL keeps a readable width: past that the table scrolls sideways instead of crushing it.
            case .url: 260
            default: 40
            }
        }

        var isSortable: Bool {
            switch self {
            case .state, .ssl, .edited, .comment: false
            default: true
            }
        }

        var headerAlignment: NSTextAlignment {
            switch self {
            case .id, .duration: .right
            default: .left
            }
        }

        /// Can't be hidden from the header menu.
        var isFixed: Bool { self == .state || self == .id || self == .url }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: ExchangeTableView
        weak var table: NSTableView?
        weak var headerMenu: NSMenu?
        private var source: [Exchange] = []
        /// Positions and stamps that belong to `source` (same generation; `parent` may already be newer).
        private var sourcePositions: [Int] = []
        private var sourceStamps: [Int] = []
        private var rows: [Exchange] = []
        /// Positions and stamps of `rows` when they are in arrival order; empty after a sorted reload.
        private var shownPositions: [Int] = []
        private var shownStamps: [Int] = []
        private var generation = -1
        private var updatingSelection = false
        private var applyScheduled = false
        private var newestPosition = -1

        private static let hiddenKey = "ExchangeTable.v3.hiddenColumns"

        static let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        static let digitFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        static let textFont = NSFont.systemFont(ofSize: 12)

        init(_ parent: ExchangeTableView) {
            self.parent = parent
        }

        // MARK: Columns

        private var userHidden: Set<Column> {
            get {
                guard let saved = UserDefaults.standard.stringArray(forKey: Self.hiddenKey) else { return [] }
                return Set(saved.compactMap(Column.init(rawValue:)))
            }
            set { UserDefaults.standard.set(newValue.map(\.rawValue), forKey: Self.hiddenKey) }
        }

        func applyColumnVisibility() {
            guard let table else { return }
            let hidden = userHidden
            for column in Column.allCases {
                table.tableColumn(withIdentifier: column.identifier)?.isHidden = hidden.contains(column)
            }
            fitURLColumn()
        }

        /// Showing or hiding a column doesn't trigger autoresizing: give URL whatever width is left.
        private func fitURLColumn() {
            guard let table, let url = table.tableColumn(withIdentifier: Column.url.identifier),
                  let width = table.enclosingScrollView?.contentView.bounds.width, width > 0 else { return }
            let visible = table.tableColumns.filter { !$0.isHidden }
            let others = visible.filter { $0 !== url }.reduce(0) { $0 + $1.width }
            let spacing = table.intercellSpacing.width * CGFloat(visible.count)
            url.width = max(url.minWidth, width - others - spacing)
        }

        private func toggleColumn(_ column: Column) {
            var hidden = userHidden
            if hidden.contains(column) { hidden.remove(column) } else { hidden.insert(column) }
            userHidden = hidden
            applyColumnVisibility()
        }

        // MARK: Updates

        func scheduleApply(_ view: ExchangeTableView) {
            parent = view
            guard !applyScheduled else { return }
            applyScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.applyScheduled = false
                self.apply(self.parent, force: false)
            }
        }

        func apply(_ view: ExchangeTableView, force: Bool) {
            parent = view
            guard let table else { return }
            if force || view.generation != generation {
                generation = view.generation
                source = view.rows
                sourcePositions = view.positions
                sourceStamps = view.stamps
                if force || !update(table, positions: view.positions, stamps: view.stamps) {
                    reload(table)
                }
            } else {
                updatingSelection = true
                syncSelection(scroll: true)
                updatingSelection = false
            }
        }

        /// No column sort: rows stay in the store's arrival order and need no sorting.
        /// (# ascending is not the same: a slow upload gets its # before a quicker request that arrives first.)
        private func isArrivalOrder(_ descriptors: [NSSortDescriptor]) -> Bool {
            descriptors.isEmpty
        }

        /// Applies a live-traffic change as row inserts, removals and redraws of the changed visible rows,
        /// instead of rebuilding every visible row (65–75 ms per reload, ten times a second, made scrolling stutter).
        /// Returns false when a full reload is needed instead.
        private func update(_ table: NSTableView, positions: [Int], stamps: [Int]) -> Bool {
            guard isArrivalOrder(table.sortDescriptors), !shownPositions.isEmpty || rows.isEmpty,
                  positions.count == source.count, stamps.count == source.count,
                  shownPositions.count == rows.count else { return false }
            var removed = IndexSet()
            var inserted = IndexSet()
            var changed = IndexSet()
            var old = 0
            var new = 0
            while old < shownPositions.count || new < positions.count {
                if new == positions.count || (old < shownPositions.count && shownPositions[old] < positions[new]) {
                    removed.insert(old); old += 1
                } else if old == shownPositions.count || positions[new] < shownPositions[old] {
                    inserted.insert(new); new += 1
                } else {
                    if shownStamps[old] != stamps[new] { changed.insert(new) }
                    old += 1; new += 1
                }
            }
            // A big change (filter-like) redraws faster in one go.
            if removed.count + inserted.count > 2_000 { return false }

            let clip = table.enclosingScrollView?.contentView
            let wasAtBottom = clip.map { $0.bounds.maxY >= table.bounds.maxY - table.rowHeight * 1.5 } ?? true
            rows = source
            shownPositions = positions
            shownStamps = stamps
            updatingSelection = true
            if !removed.isEmpty || !inserted.isEmpty {
                // Rows removed or inserted above the first visible one would slide the content under the reader
                // (the store trims the oldest rows at its cap): shift the scroll position by the same amount.
                let firstVisible = table.rows(in: table.visibleRect).location
                let removedAbove = removed.count(in: 0..<max(firstVisible, 0))
                table.beginUpdates()
                if !removed.isEmpty { table.removeRows(at: removed, withAnimation: []) }
                if !inserted.isEmpty { table.insertRows(at: inserted, withAnimation: []) }
                table.endUpdates()
                let newFirst = firstVisible - removedAbove
                let insertedAbove = inserted.count(in: 0..<max(newFirst, 0))
                let shift = insertedAbove - removedAbove
                if shift != 0, !wasAtBottom, let clip {
                    var origin = clip.bounds.origin
                    origin.y = max(0, origin.y + CGFloat(shift) * (table.rowHeight + table.intercellSpacing.height))
                    clip.scroll(to: origin)
                    table.enclosingScrollView?.reflectScrolledClipView(clip)
                }
            }
            if !changed.isEmpty {
                // All changed rows: AppKit touches only rows it has loaded, including the ones prepared off screen.
                table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            }
            syncSelection(scroll: false)
            updatingSelection = false
            followArrivals(table, wasAtBottom: wasAtBottom)
            return true
        }

        private func reload(_ table: NSTableView) {
            let clip = table.enclosingScrollView?.contentView
            let wasAtBottom = clip.map { $0.bounds.maxY >= table.bounds.maxY - table.rowHeight * 1.5 } ?? true
            if isArrivalOrder(table.sortDescriptors) {
                rows = source
                let consistent = sourcePositions.count == source.count && sourceStamps.count == source.count
                shownPositions = consistent ? sourcePositions : []
                shownStamps = consistent ? sourceStamps : []
            } else {
                rows = sorted(source, by: table.sortDescriptors)
                shownPositions = []
                shownStamps = []
            }
            updatingSelection = true
            table.reloadData()
            syncSelection(scroll: false)
            updatingSelection = false
            followArrivals(table, wasAtBottom: wasAtBottom)
        }

        /// Stripes only behind real rows: an empty list shows a plain background under the empty-state text.
        private func updateStripes(_ table: NSTableView) {
            let wanted = !rows.isEmpty
            if table.usesAlternatingRowBackgroundColors != wanted { table.usesAlternatingRowBackgroundColors = wanted }
        }

        private func followArrivals(_ table: NSTableView, wasAtBottom: Bool) {
            updateStripes(table)
            // An arrival is a new last position in the whole store, not in the filtered rows: widening the
            // filter isn't one. Positions are never reused, so clears and proxy restarts need no reset.
            let newest = parent.storeNewestID
            let arrived = parent.storeNewestPosition > newestPosition
            if parent.autoSelect, arrived, let index = rows.firstIndex(where: { $0.id == newest }) {
                // Auto Select: jump to the request that just arrived.
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                table.scrollRowToVisible(index)
                let binding = parent.$selection
                DispatchQueue.main.async { binding.wrappedValue = newest }
            } else if wasAtBottom, !rows.isEmpty, followsTail(table.sortDescriptors) {
                // Follow new traffic only in arrival order and when the list was already scrolled to the end.
                table.scrollRowToVisible(rows.count - 1)
            }
            newestPosition = max(newestPosition, parent.storeNewestPosition)
        }

        private func followsTail(_ descriptors: [NSSortDescriptor]) -> Bool {
            guard let first = descriptors.first else { return true }
            return (first.key == Column.id.rawValue || first.key == Column.time.rawValue) && first.ascending
        }

        private func sorted(_ rows: [Exchange], by descriptors: [NSSortDescriptor]) -> [Exchange] {
            guard let descriptor = descriptors.first, let key = descriptor.key, let column = Column(rawValue: key) else { return rows }
            let ascending = descriptor.ascending
            // Keys are built once per row, not inside the comparator (string keys made sorting 20k rows take 70 ms).
            func ordered<T: Comparable>(_ value: (Exchange) -> T) -> [Exchange] {
                let keyed = rows.map { (key: value($0), row: $0) }
                return keyed.sorted { ascending ? $0.key < $1.key : $0.key > $1.key }.map(\.row)
            }
            switch column {
            case .id: return ascending ? rows.sorted { $0.id < $1.id } : rows.sorted { $0.id > $1.id }
            case .url: return ordered { $0.url }
            case .client: return ordered { $0.client?.listName ?? "" }
            case .method: return ordered { $0.method }
            case .status: return ordered { effectiveStatus($0) ?? -1 }
            case .time: return ordered { $0.startedAt }
            case .duration: return ordered { $0.duration ?? -1 }
            case .request: return ordered { $0.kind == .tunnel ? $0.bytesUp : $0.requestBody.totalSize }
            case .response: return ordered { $0.kind == .tunnel ? $0.bytesDown : $0.responseBody.totalSize }
            default: return rows
            }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let table = self.table else { return }
                self.reload(table)
            }
        }

        private func syncSelection(scroll: Bool) {
            guard let table else { return }
            guard let id = parent.selection, let row = rows.firstIndex(where: { $0.id == id }) else {
                if table.selectedRow != -1 { table.deselectAll(nil) }
                return
            }
            if table.selectedRow != row {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if scroll { table.scrollRowToVisible(row) }
            }
        }

        func copySelectedURL() {
            guard let table, rows.indices.contains(table.selectedRow) else { return }
            Pasteboard.copy(rows[table.selectedRow].url)
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updatingSelection, let table else { return }
            let row = table.selectedRow
            let id = rows.indices.contains(row) ? rows[row].id : nil
            guard parent.selection != id else { return }
            // Write the binding after AppKit's callback returns: the SwiftUI update it causes may touch the table.
            let binding = parent.$selection
            DispatchQueue.main.async { binding.wrappedValue = id }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue), rows.indices.contains(row) else { return nil }
            let exchange = rows[row]
            switch column {
            case .state:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? DotCell ?? DotCell(identifier: column.identifier)
                cell.color = Self.stateColor(exchange)
                cell.setAccessibilityLabel(Self.stateName(exchange))
                return cell
            case .method, .status:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? BadgeCell ?? BadgeCell(identifier: column.identifier)
                if column == .method {
                    cell.set(text: exchange.method, tone: .neutral)
                } else {
                    let (text, tone) = Self.statusBadge(exchange)
                    cell.set(text: text, tone: tone)
                }
                return cell
            case .edited:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? RuleBadgeCell ?? RuleBadgeCell(identifier: column.identifier)
                cell.set(rules: exchange.appliedRules)
                return cell
            default:
                break
            }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? LabelCell
                ?? LabelCell(identifier: column.identifier, withIcon: column == .client || column == .ssl || column == .url)
            let field = cell.label
            field.textColor = .labelColor
            field.alignment = .left
            field.toolTip = nil
            cell.toolTip = nil
            switch column {
            case .id:
                field.font = Self.digitFont
                field.alignment = .right
                field.stringValue = String(exchange.id)
            case .url:
                field.font = Self.monoFont
                field.stringValue = exchange.url
                field.toolTip = exchange.url
                // The space stays empty for other requests, so the URLs line up.
                cell.icon.image = exchange.appliedRules.isEmpty ? nil : Self.overrideImage
                cell.icon.toolTip = exchange.appliedRules.isEmpty ? nil : "Changed by: " + exchange.appliedRules.joined(separator: ", ")
                cell.icon.setAccessibilityLabel(exchange.appliedRules.isEmpty ? nil : "Changed by rules")
            case .client:
                field.font = Self.monoFont
                field.stringValue = exchange.client?.listName ?? "–"
                // Unknown client: just the dash, no placeholder icon.
                cell.icon.image = exchange.client.map { AppIcons.icon(for: $0) }
                field.toolTip = exchange.client.map { "\($0.listName)\n\($0.executablePath)" }
            case .time:
                field.font = Self.monoFont
                field.stringValue = ExchangeFormatting.clock(exchange)
            case .duration:
                field.font = Self.monoFont
                field.alignment = .right
                field.stringValue = Self.dash(ExchangeFormatting.duration(exchange))
            case .request:
                field.font = Self.monoFont
                field.stringValue = Self.size(exchange.kind == .tunnel ? exchange.bytesUp : exchange.requestBody.totalSize)
            case .response:
                field.font = Self.monoFont
                field.stringValue = Self.size(exchange.kind == .tunnel ? exchange.bytesDown : exchange.responseBody.totalSize)
            case .ssl:
                // Blank unless HTTPS was decoded: then a small lock.
                field.stringValue = ""
                cell.icon.imageScaling = .scaleNone
                cell.icon.contentTintColor = .secondaryLabelColor
                cell.icon.image = Self.isDecodedHTTPS(exchange) ? Self.lockImage : nil
                cell.icon.setAccessibilityLabel(Self.isDecodedHTTPS(exchange) ? "HTTPS decoded" : nil)
                cell.toolTip = Self.sslHelp(exchange)
            case .comment:
                field.font = Self.textFont
                field.stringValue = ""
            default:
                break
            }
            if field.stringValue == "–" { field.textColor = .tertiaryLabelColor }
            return cell
        }

        // MARK: Formatting

        static func dash(_ text: String) -> String { text.isEmpty ? "–" : text }

        static func size(_ bytes: Int) -> String {
            bytes == 0 ? "–" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }

        static func isDecodedHTTPS(_ exchange: Exchange) -> Bool {
            exchange.url.hasPrefix("https://") && exchange.kind == .http
        }

        static let lockImage: NSImage? = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "HTTPS decoded")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))

        /// In front of the URL when a rule changed or answered the request.
        static let overrideImage: NSImage? = NSImage(systemSymbolName: "pencil.circle.fill", accessibilityDescription: "Changed by rules")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [.white, .systemPurple])))

        static func sslHelp(_ exchange: Exchange) -> String? {
            guard exchange.url.hasPrefix("https://") else { return nil }
            return exchange.kind == .http ? "HTTPS decoded" : "HTTPS not decoded"
        }

        static func stateColor(_ exchange: Exchange) -> NSColor {
            switch exchange.state {
            case .active: .systemOrange
            case .completed: .systemGreen
            case .failed: .systemRed
            }
        }

        static func stateName(_ exchange: Exchange) -> String {
            switch exchange.state {
            case .active: "In progress"
            case .completed: "Done"
            case .failed: "Failed"
            }
        }

        /// "200" green, "404" red, "Active" orange; encrypted tunnels show 200 once the server answered CONNECT.
        static func statusBadge(_ exchange: Exchange) -> (String, BadgeCell.Tone) {
            if case .failed = exchange.state, exchange.statusCode == nil { return ("Failed", .red) }
            if exchange.kind == .tunnel {
                if case .failed = exchange.state { return ("Failed", .red) }
                return exchange.state == .active ? ("Active", .orange) : ("200", .green)
            }
            guard let code = exchange.statusCode else { return ("Active", .orange) }
            switch code {
            case 400...: return (String(code), .red)
            case 300..<400: return (String(code), .neutral)
            case 100..<200: return (String(code), .neutral)
            default: return (String(code), .green)
            }
        }

        static func statusColor(_ exchange: Exchange) -> NSColor {
            statusBadge(exchange).1.foreground
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if menu === headerMenu {
                let hidden = userHidden
                for column in Column.allCases where !column.isFixed {
                    let item = ClosureMenuItem(column.menuTitle) { [weak self] in self?.toggleColumn(column) }
                    item.state = hidden.contains(column) ? .off : .on
                    menu.addItem(item)
                }
                return
            }
            guard let table, rows.indices.contains(table.clickedRow) else { return }
            let exchange = rows[table.clickedRow]
            for item in parent.actions.menu(for: exchange).items {
                item.menu?.removeItem(item)
                menu.addItem(item)
            }
        }
    }
}

/// Table subclass that answers Edit ▸ Copy with the selected URL.
final class ExchangeNSTableView: NSTableView {
    var copyHandler: (() -> Void)?

    @objc func copy(_ sender: Any?) {
        copyHandler?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selectedRow >= 0 }
        return super.validateUserInterfaceItem(item)
    }
}

/// Text, optionally after a 16 pt icon (Client column; mark of a changed request before its URL).
private final class LabelCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    let icon = NSImageView()

    init(identifier: NSUserInterfaceItemIdentifier, withIcon: Bool) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
        textField = label
        var constraints = [
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if withIcon {
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyUpOrDown
            addSubview(icon)
            imageView = icon
            constraints += [
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            ]
        } else {
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// The request state dot.
private final class DotCell: NSTableCellView {
    var color: NSColor = .systemGreen {
        didSet { needsDisplay = true }
    }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        let side: CGFloat = 8
        let rect = NSRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        color.setFill()
        NSBezierPath(ovalIn: rect).fill()
    }
}

/// A small rounded badge: method ("CONNECT") or status ("200", "Active").
final class BadgeCell: NSTableCellView {
    enum Tone {
        case neutral, green, orange, red

        var foreground: NSColor {
            switch self {
            case .neutral: .secondaryLabelColor
            case .green: .systemGreen
            case .orange: .systemOrange
            case .red: .systemRed
            }
        }

        var background: NSColor {
            switch self {
            case .neutral: NSColor.labelColor.withAlphaComponent(0.07)
            case .green: NSColor.systemGreen.withAlphaComponent(0.16)
            case .orange: NSColor.systemOrange.withAlphaComponent(0.2)
            case .red: NSColor.systemRed.withAlphaComponent(0.18)
            }
        }
    }

    private var text = ""
    private var tone = Tone.neutral
    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(text: String, tone: Tone) {
        guard text != self.text || tone != self.tone else { return }
        self.text = text
        self.tone = tone
        setAccessibilityLabel(text)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: tone.foreground]
        let string = NSAttributedString(string: text, attributes: attributes)
        let size = string.size()
        let width = min(size.width + 10, bounds.width - 2)
        let height: CGFloat = 17
        let box = NSRect(x: 1, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
        tone.background.setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        let textRect = NSRect(x: box.minX + 5, y: box.midY - size.height / 2, width: width - 10, height: size.height)
        string.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// Purple capsule with the first applied rule's name (+N for more).
private final class RuleBadgeCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .semibold)
        label.textColor = .systemPurple
        label.lineBreakMode = .byTruncatingTail
        label.wantsLayer = true
        label.layer?.cornerRadius = 7
        label.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.15).cgColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(rules: [String]) {
        label.isHidden = rules.isEmpty
        guard let first = rules.first else { return }
        let text = rules.count > 1 ? "\(first) +\(rules.count - 1)" : first
        label.stringValue = "  \(text)  "
        label.toolTip = "Changed by: " + rules.joined(separator: ", ")
        label.setAccessibilityLabel("Rules: " + rules.joined(separator: ", "))
        // Layer colors don't follow appearance changes on their own.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            label.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.15).cgColor
        }
    }
}

/// NSMenuItem that runs a closure. (Subclassing NSMenuItem clashes with its nonisolated initializers.)
func ClosureMenuItem(_ title: String, enabled: Bool = true, handler: @escaping () -> Void) -> NSMenuItem {
    let target = MenuActionTarget(handler)
    let item = NSMenuItem(title: title, action: enabled ? #selector(MenuActionTarget.fire) : nil, keyEquivalent: "")
    item.target = target
    // `target` is weak: the represented object keeps the closure alive as long as the item.
    item.representedObject = target
    item.isEnabled = enabled
    return item
}

private final class MenuActionTarget: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func fire() { handler() }
}
