import SnifferCore
import SnifferRules
import SwiftUI

/// The main window: source list, type filter bar, request table, request | response, bottom status bar.
/// The body itself observes almost nothing: live data is read by small child views so a busy proxy
/// redraws only the table, the counts and the selected request.
struct MainView: View {
    let model: AppModel
    let router: AppRouter

    @State private var list = TrafficListModel()
    @State private var filter = TrafficFilter()
    @State private var selection: Exchange.ID?
    @State private var actions: ExchangeActions
    @State private var showingFilterRow = false
    @AppStorage("autoSelect") private var autoSelect = false
    @AppStorage("tableSplit") private var tableSplit = 0.55
    @FocusState private var searchFocused: Bool
    @Environment(\.openWindow) private var openWindow

    init(model: AppModel, pins: PinStore, router: AppRouter) {
        self.model = model
        self.router = router
        _actions = State(initialValue: ExchangeActions(model: model, pins: pins, router: router))
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(store: model.capture.store, actions: actions, selection: $filter.source)
                .navigationSplitViewColumnWidth(min: 190, ideal: 250, max: 420)
        } detail: {
            VStack(spacing: 0) {
                HelperBanner(model: model, router: router)
                TypeFilterBar(kind: $filter.kind)
                if showingFilterRow {
                    Divider()
                    FilterRow(filter: $filter, searchFocused: $searchFocused) {
                        filter = TrafficFilter(source: filter.source, kind: filter.kind)
                    }
                }
                Divider()
                ResizableSplit(axis: .vertical, fraction: $tableSplit, minFirst: 120, minSecond: 160) {
                    TrafficTable(model: model, list: list, actions: actions, autoSelect: autoSelect, selection: $selection) {
                        filter = TrafficFilter()
                    }
                } second: {
                    SelectedExchangeView(store: model.capture.store, selection: selection, actions: actions)
                }
                NoticeBar(actions: actions)
                Divider()
                BottomBar(
                    model: model,
                    list: list,
                    selection: selection,
                    filterActive: showingFilterRow || filter.status != .any || filter.method != nil || !filter.search.isEmpty,
                    autoSelect: $autoSelect,
                    toggleFilter: { showingFilterRow.toggle() }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar { toolbar }
        .navigationTitle("Sniffer")
        .toolbar(removing: .title)
        .focusedSceneValue(\.selectedExchangeID, selection)
        .focusedSceneValue(\.exchangeActions, actions)
        .onAppear {
            actions.openWindow = openWindow
            list.attach(model.capture.store)
        }
        .onChange(of: filter) { list.setFilter(filter) }
        .onChange(of: model.capture.store.epoch) { selection = nil }
        .alert("Couldn't create the rule", isPresented: Binding(get: { actions.errorMessage != nil }, set: { if !$0 { actions.errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(actions.errorMessage ?? "")
        }
        .background {
            // Cmd+F opens the filter row and focuses its search field; inside a body it searches that body.
            Button("Find") {
                if let search = TextSearch.fieldInUse ?? (NSApp.keyWindow?.firstResponder as? LocalCopyTextView)?.search {
                    search.focus()
                    return
                }
                showingFilterRow = true
                DispatchQueue.main.async { searchFocused = true }
            }
            .keyboardShortcut("f")
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            RecordButton(capture: model.capture)
            Button(action: newRule) {
                Label("New Rule", systemImage: "square.and.pencil")
            }
            .help("New Map Local rule: from the selected response, or a blank one")
            Button {
                model.capture.store.clear()
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .help("Clear the session (⌘K)")
            .accessibilityLabel("Clear session")
        }
        ToolbarItem(placement: .principal) {
            CaptureStatusView(capture: model.capture)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            SystemProxyToggle(model: model, style: .icon)
            Button {
                openWindow(id: WindowID.rules)
            } label: {
                Label("Rules", systemImage: "wand.and.stars")
            }
            .help("Rules (⇧⌘R)")
            SettingsLink {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Settings (⌘,)")
        }
    }

    /// A Map Local rule from the selected response when there is one, else a blank Map Local rule.
    private func newRule() {
        if let selection, let exchange = model.capture.store.exchange(id: selection),
           exchange.kind == .http, exchange.statusCode != nil {
            actions.createMapLocal(from: exchange)
        } else {
            actions.createBlankMapLocal()
        }
    }

}

/// The detail pane for the selected request; the only view that re-reads it as it updates.
private struct SelectedExchangeView: View {
    let store: TrafficStore
    let selection: Exchange.ID?
    let actions: ExchangeActions

    var body: some View {
        if let selection, let exchange = store.exchange(id: selection) {
            ExchangeDetailView(exchange: exchange, actions: actions)
        } else {
            QuietMessage(title: "No request selected")
        }
    }
}

private struct TrafficTable: View {
    let model: AppModel
    let list: TrafficListModel
    let actions: ExchangeActions
    let autoSelect: Bool
    @Binding var selection: Exchange.ID?
    let resetFilter: () -> Void

    var body: some View {
        ExchangeTableView(
            rows: list.rows,
            positions: list.positions,
            stamps: list.stamps,
            generation: list.generation,
            autoSelect: autoSelect,
            storeNewestID: list.newestID,
            storeNewestPosition: list.newestPosition,
            selection: $selection,
            actions: actions
        )
        .overlay {
            if list.total == 0 {
                EmptyTrafficHint(model: model)
            } else if list.rows.isEmpty {
                VStack(spacing: 6) {
                    Text("No matching requests")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("\(list.total) requests are hidden by the current filter.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                    Button("Show All", action: resetFilter)
                        .controlSize(.small)
                }
            }
        }
    }
}

private struct NoticeBar: View {
    let actions: ExchangeActions

    var body: some View {
        if let notice = actions.notice {
            Divider()
            HStack {
                Image(systemName: "info.circle").accessibilityHidden(true)
                Text(notice)
                Spacer()
                Button {
                    actions.dismissNotice()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.12))
        }
    }
}

/// Keys for the Capture menu commands.
struct SelectedExchangeKey: FocusedValueKey { typealias Value = Exchange.ID }
struct ExchangeActionsKey: FocusedValueKey { typealias Value = ExchangeActions }

extension FocusedValues {
    var selectedExchangeID: Exchange.ID? {
        get { self[SelectedExchangeKey.self] }
        set { self[SelectedExchangeKey.self] = newValue }
    }

    var exchangeActions: ExchangeActions? {
        get { self[ExchangeActionsKey.self] }
        set { self[ExchangeActionsKey.self] = newValue }
    }
}

// MARK: - Toolbar pieces

/// Pause stops adding new requests to the list; the proxy keeps forwarding traffic.
private struct RecordButton: View {
    let capture: CaptureController

    var body: some View {
        Button {
            capture.isRecording.toggle()
        } label: {
            Label(capture.isRecording ? "Pause" : "Record",
                  systemImage: capture.isRecording ? "pause.circle" : "record.circle")
        }
        .help(capture.isRecording ? "Pause recording: traffic still flows, new requests aren't listed" : "Resume recording")
    }
}

/// "● Sniffer | Listening on 127.0.0.1:9190": green while recording, grey when paused or stopped.
private struct CaptureStatusView: View {
    let capture: CaptureController

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text("Sniffer")
            Text("|").foregroundStyle(.tertiary)
            switch capture.status {
            case .listening(let port):
                HStack(spacing: 4) {
                    Text(capture.isRecording ? "Listening on" : "Paused on")
                    Text("127.0.0.1:\(String(port))").fontWeight(.semibold)
                }
            case .stopped:
                Text("Not listening")
            case .failed(let message):
                Text("Can't listen").help(message)
            }
        }
        .font(.system(size: 13))
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)
    }

    private var dotColor: Color {
        switch capture.status {
        case .listening: capture.isRecording ? .green : .secondary
        case .stopped: .secondary
        case .failed: .red
        }
    }
}

// MARK: - Filter bar

/// All | HTTP HTTPS WebSocket | JSON Form XML JS CSS GraphQL Document Media Other
private struct TypeFilterBar: View {
    @Binding var kind: KindFilter

    var body: some View {
        // Scrolls sideways in narrow windows instead of truncating the titles.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                item(.all)
                separator
                ForEach(KindFilter.protocols) { item($0) }
                separator
                ForEach(KindFilter.contentTypes) { item($0) }
            }
            .padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 30)
    }

    private var separator: some View {
        Divider().frame(height: 14).padding(.horizontal, 4)
    }

    private func item(_ value: KindFilter) -> some View {
        Button {
            kind = value
        } label: {
            Text(value.title)
                .font(.system(size: 12.5))
                .fixedSize()
                .foregroundStyle(kind == value ? Color.primary : Color.secondary)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background {
                    if kind == value {
                        RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.1))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(value.help)
        .accessibilityAddTraits(kind == value ? .isSelected : [])
    }
}

/// Search, method and status: shown by the Filter button or ⌘F.
private struct FilterRow: View {
    @Binding var filter: TrafficFilter
    var searchFocused: FocusState<Bool>.Binding
    let reset: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Search URL, body, status:4xx, method:POST, host:api", text: $filter.search)
                .textFieldStyle(.roundedBorder)
                .focused(searchFocused)
                .frame(minWidth: 220, maxWidth: 420)
            Picker("Method", selection: $filter.method) {
                Text("Any Method").tag(String?.none)
                Divider()
                ForEach(TrafficFilter.methods, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .labelsHidden()
            .fixedSize()
            Picker("Status", selection: $filter.status) {
                ForEach(StatusFilter.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Spacer()
            if filter.status != .any || filter.method != nil || !filter.search.isEmpty {
                Button("Reset", action: reset)
                    .buttonStyle(.link)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 32)
    }
}

// MARK: - Bottom bar

/// Clear, Filter, Auto Select · "1/22 rows selected" · active feature badges.
private struct BottomBar: View {
    let model: AppModel
    let list: TrafficListModel
    let selection: Exchange.ID?
    let filterActive: Bool
    @Binding var autoSelect: Bool
    let toggleFilter: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button {
                model.capture.store.clear()
            } label: {
                Label("Clear", systemImage: "trash")
            }
            Button(action: toggleFilter) {
                Label("Filter", systemImage: "line.3.horizontal.decrease")
            }
            .tint(filterActive ? .accentColor : nil)
            .help("Search, method and status filters (⌘F)")
            Toggle("Auto Select", isOn: $autoSelect)
                .toggleStyle(.button)
                .help("Select each new request as it arrives")
            Spacer(minLength: 8)
            // Gets only the room the buttons and badges leave, and disappears when it doesn't fit.
            ViewThatFits(in: .horizontal) {
                Text(selectedText)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
            .layoutPriority(-1)
            Spacer(minLength: 8)
            badges
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.small)
        .padding(.horizontal, 8)
        .frame(height: 32)
    }

    private var selectedText: String {
        let shown = list.rows.count
        let selected = selection.map { id in list.rows.contains { $0.id == id } ? 1 : 0 } ?? 0
        return "\(selected)/\(shown) rows selected"
    }

    @ViewBuilder
    private var badges: some View {
        let kinds = activeRuleKinds
        HStack(spacing: 4) {
            if kinds.contains(.mapLocal) { FeatureBadge(text: "Map Local") }
            if kinds.contains(.mapRemote) { FeatureBadge(text: "Map Remote") }
            if kinds.contains(.block) { FeatureBadge(text: "Block List") }
            if kinds.contains(.script) { FeatureBadge(text: "Scripting") }
            if model.systemProxy.isOn { FeatureBadge(text: "Proxy Overridden") }
        }
        .fixedSize()
    }

    /// Kinds of rules that run now (imported rules waiting for review don't).
    private var activeRuleKinds: Set<RuleKind> {
        var kinds = Set<RuleKind>()
        for folder in model.rules.folders where folder.enabled {
            for rule in folder.rules where rule.enabled && !rule.needsReview { kinds.insert(rule.kind) }
        }
        return kinds
    }
}

private struct FeatureBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Color.primary.opacity(0.14), in: .capsule)
    }
}

/// Shown in the empty table before any traffic arrives: how to get some.
private struct EmptyTrafficHint: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var capture: CaptureController { model.capture }
    private var proxy: SystemProxyController { model.systemProxy }

    var body: some View {
        VStack(spacing: 6) {
            Text("No requests yet")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            switch capture.status {
            case .listening(let port):
                HStack(spacing: 8) {
                    if !proxy.showsOn {
                        Button("Override macOS Proxy", action: overrideProxy)
                            .disabled(proxy.pendingOn != nil || proxy.state == .checking || proxy.state == .working)
                    }
                    Button("Install Certificate on Simulators…") { openWindow(id: WindowID.simulatorCertificates) }
                }
                .controlSize(.small)
                .padding(.vertical, 4)
                Text("Or point a client at Sniffer:")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                Text("curl -x http://127.0.0.1:\(String(port)) http://example.com")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            case .failed(let message):
                Text(message).font(.callout).foregroundStyle(.red)
            case .stopped:
                EmptyView()
            }
        }
        .padding(20)
    }

    /// No helper yet: the Welcome window explains and installs it.
    private func overrideProxy() {
        switch proxy.state {
        case .needsInstall:
            openWindow(id: WindowID.onboarding)
            NSApp.activate()
        default:
            Task { await model.toggleSystemProxy() }
        }
    }
}
