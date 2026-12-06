import AppKit
import SnifferCore
import SwiftUI

/// The request list: an NSTableView, because it stays smooth with tens of thousands of rows that update
/// ten times a second. Only visible cells are built; reloads keep the selection and follow the tail.
struct ExchangeTableView: NSViewRepresentable {
    let rows: [Exchange]
    let generation: Int
    let showsRules: Bool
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
        // Only Path has the autoresizing mask, so it alone absorbs width changes.
        table.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
        table.rowHeight = 20
        table.intercellSpacing = NSSize(width: 6, height: 0)
        table.setAccessibilityLabel("Requests")
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.width = column.width
            tableColumn.minWidth = column.minWidth
            tableColumn.headerCell.alignment = column.alignment
            tableColumn.resizingMask = column == .path ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            if column.isSortable {
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            }
            table.addTableColumn(tableColumn)
        }
        table.autosaveName = "ExchangeTable.v2"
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
        case id, client, method, host, path, status, time, duration, size, rules

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

        var title: String {
            switch self {
            case .id: "#"
            case .client: "Client"
            case .method: "Method"
            case .host: "Host"
            case .path: "Path"
            case .status: "Status"
            case .time: "Time"
            case .duration: "Duration"
            case .size: "Size"
            case .rules: "Rules"
            }
        }

        var width: CGFloat {
            switch self {
            case .id: 44
            case .client: 150
            case .method: 62
            case .host: 190
            case .path: 320
            case .status: 56
            case .time: 92
            case .duration: 66
            case .size: 66
            case .rules: 120
            }
        }

        var minWidth: CGFloat {
            switch self {
            case .id, .method, .status: 36
            default: 50
            }
        }

        var isSortable: Bool {
            switch self {
            case .id, .method, .host, .status, .duration, .size: true
            default: false
            }
        }

        /// Hidden until the user turns them on from the header menu, so the table fits narrow windows.
        static let hiddenByDefault: Set<Column> = [.client, .time, .duration]

        var alignment: NSTextAlignment {
            switch self {
            case .id, .duration, .size: .right
            default: .left
            }
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: ExchangeTableView
        weak var table: NSTableView?
        weak var headerMenu: NSMenu?
        private var source: [Exchange] = []
        private var rows: [Exchange] = []
        private var generation = -1
        private var updatingSelection = false
        private var applyScheduled = false
        private var showsRules = false

        private static let hiddenKey = "ExchangeTable.hiddenColumns"

        private let monoFont = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 0.5, weight: .regular)
        private let digitFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize + 0.5, weight: .regular)
        private let textFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize + 0.5)

        init(_ parent: ExchangeTableView) {
            self.parent = parent
        }

        // MARK: Columns

        private var userHidden: Set<Column> {
            get {
                guard let saved = UserDefaults.standard.stringArray(forKey: Self.hiddenKey) else { return Column.hiddenByDefault }
                return Set(saved.compactMap(Column.init(rawValue:)))
            }
            set { UserDefaults.standard.set(newValue.map(\.rawValue), forKey: Self.hiddenKey) }
        }

        func applyColumnVisibility() {
            guard let table else { return }
            let hidden = userHidden
            for column in Column.allCases {
                let isHidden = hidden.contains(column) || (column == .rules && !showsRules)
                table.tableColumn(withIdentifier: column.identifier)?.isHidden = isHidden
            }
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
            if view.showsRules != showsRules {
                showsRules = view.showsRules
                applyColumnVisibility()
            }
            if force || view.generation != generation {
                generation = view.generation
                source = view.rows
                reload(table)
            } else {
                updatingSelection = true
                syncSelection(scroll: true)
                updatingSelection = false
            }
        }

        private func reload(_ table: NSTableView) {
            let clip = table.enclosingScrollView?.contentView
            let wasAtBottom = clip.map { $0.bounds.maxY >= table.bounds.maxY - table.rowHeight * 1.5 } ?? true
            rows = sorted(source, by: table.sortDescriptors)
            updatingSelection = true
            table.reloadData()
            syncSelection(scroll: false)
            updatingSelection = false
            // Follow new traffic only in arrival order and when the list was already scrolled to the end.
            if wasAtBottom, !rows.isEmpty, followsTail(table.sortDescriptors) {
                table.scrollRowToVisible(rows.count - 1)
            }
        }

        private func followsTail(_ descriptors: [NSSortDescriptor]) -> Bool {
            guard let first = descriptors.first else { return true }
            return first.key == Column.id.rawValue && first.ascending
        }

        private func sorted(_ rows: [Exchange], by descriptors: [NSSortDescriptor]) -> [Exchange] {
            guard let descriptor = descriptors.first, let key = descriptor.key, let column = Column(rawValue: key) else { return rows }
            let ascending = descriptor.ascending
            func ordered<T: Comparable>(_ value: (Exchange) -> T) -> [Exchange] {
                rows.sorted { ascending ? value($0) < value($1) : value($0) > value($1) }
            }
            switch column {
            case .id: return ascending ? rows.sorted { $0.id < $1.id } : rows.sorted { $0.id > $1.id }
            case .method: return ordered { $0.method }
            case .host: return ordered { $0.host }
            case .status: return ordered { $0.statusCode ?? -1 }
            case .duration: return ordered { $0.duration ?? -1 }
            case .size: return ordered { $0.kind == .tunnel ? $0.bytesDown : $0.responseBody.totalSize }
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
            if column == .rules {
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? RuleBadgeCell ?? RuleBadgeCell(identifier: column.identifier)
                cell.set(rules: exchange.appliedRules)
                return cell
            }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? LabelCell ?? LabelCell(identifier: column.identifier, alignment: column.alignment)
            let field = cell.label
            field.textColor = .labelColor
            switch column {
            case .id:
                field.font = digitFont
                field.stringValue = String(exchange.id)
                field.textColor = .secondaryLabelColor
            case .client:
                field.font = textFont
                field.stringValue = exchange.client?.displayName ?? "—"
                if exchange.client == nil { field.textColor = .tertiaryLabelColor }
            case .method:
                field.font = monoFont
                field.stringValue = exchange.method
                field.textColor = Self.methodColor(exchange.method)
            case .host:
                field.font = textFont
                field.stringValue = exchange.port == 80 || exchange.port == 443 ? exchange.host : "\(exchange.host):\(exchange.port)"
            case .path:
                field.font = monoFont
                field.stringValue = exchange.kind == .tunnel ? Self.tunnelNote(exchange) : ExchangeFormatting.path(exchange)
                if exchange.kind == .tunnel { field.textColor = .secondaryLabelColor }
            case .status:
                field.font = digitFont
                field.stringValue = ExchangeFormatting.status(exchange)
                field.textColor = Self.statusColor(exchange)
            case .time:
                field.font = digitFont
                field.stringValue = ExchangeFormatting.clock(exchange)
                field.textColor = .secondaryLabelColor
            case .duration:
                field.font = digitFont
                field.stringValue = ExchangeFormatting.duration(exchange)
            case .size:
                field.font = digitFont
                field.stringValue = ExchangeFormatting.size(exchange)
            case .rules:
                break
            }
            field.toolTip = column == .path || column == .host ? exchange.url : nil
            return cell
        }

        static func tunnelNote(_ exchange: Exchange) -> String {
            if case .failed = exchange.state { return "HTTPS failed" }
            return "HTTPS not decoded"
        }

        static func methodColor(_ method: String) -> NSColor {
            switch method {
            case "GET": .systemTeal
            case "POST": .systemOrange
            case "PUT", "PATCH": .systemPurple
            case "DELETE": .systemRed
            case "CONNECT": .secondaryLabelColor
            default: .labelColor
            }
        }

        static func statusColor(_ exchange: Exchange) -> NSColor {
            if case .failed = exchange.state { return .systemRed }
            guard let code = exchange.statusCode else { return .secondaryLabelColor }
            switch code {
            case 500...: return .systemRed
            case 400..<500: return .systemOrange
            case 300..<400: return .secondaryLabelColor
            default: return .systemGreen
            }
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if menu === headerMenu {
                let hidden = userHidden
                for column in Column.allCases where column != .id {
                    let item = ClosureMenuItem(column.title) { [weak self] in self?.toggleColumn(column) }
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

private final class LabelCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = identifier.rawValue == "path" ? .byTruncatingMiddle : .byTruncatingTail
        label.alignment = alignment
        label.translatesAutoresizingMaskIntoConstraints = false
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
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
