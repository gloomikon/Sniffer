import SnifferCore
import SwiftUI

/// The main window: sidebar, filter bar, request table, detail split.
/// The body itself observes almost nothing: live data is read by small child views so a busy proxy
/// redraws only the table, the counts and the selected request.
struct MainView: View {
    let model: AppModel
    let router: AppRouter

    @State private var list = TrafficListModel()
    @State private var filter = TrafficFilter()
    @State private var selection: Exchange.ID?
    @State private var actions: ExchangeActions
    @State private var showingSetup = false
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
                .navigationSplitViewColumnWidth(min: 180, ideal: 230, max: 360)
        } detail: {
            VSplitView {
                VStack(spacing: 0) {
                    FilterBar(filter: $filter, list: list)
                    Divider()
                    TrafficTable(model: model, list: list, actions: actions, selection: $selection) {
                        filter = TrafficFilter()
                    }
                }
                .frame(minHeight: 180, idealHeight: 380)
                SelectedExchangeView(store: model.capture.store, selection: selection, actions: actions)
                    .frame(minHeight: 160, idealHeight: 320)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    NoticeBar(actions: actions)
                    StatusBar(model: model)
                }
            }
        }
        .searchable(text: $filter.search, placement: .toolbar, prompt: "URL, body, status:4xx, method:POST")
        .searchFocused($searchFocused)
        .toolbar { toolbar }
        .navigationTitle("Sniffer")
        .focusedSceneValue(\.selectedExchangeID, selection)
        .focusedSceneValue(\.exchangeActions, actions)
        .onAppear {
            actions.openWindow = openWindow
            list.attach(model.capture.store)
            checkFirstRun()
        }
        .onChange(of: filter) { list.setFilter(filter) }
        .onChange(of: model.capture.store.epoch) { selection = nil }
        .sheet(isPresented: $showingSetup, onDismiss: { router.setupSheetSeen = true }) {
            SetupSheet(model: model)
        }
        .alert("Couldn't create the rule", isPresented: Binding(get: { actions.errorMessage != nil }, set: { if !$0 { actions.errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(actions.errorMessage ?? "")
        }
        .background {
            // Cmd+F focuses the search field.
            Button("Find") { searchFocused = true }
                .keyboardShortcut("f")
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            CaptureStatusView(capture: model.capture)
        }
        ToolbarItem {
            SystemProxyToggle(model: model)
        }
        ToolbarItem {
            Button {
                model.capture.store.clear()
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .help("Clear the session (⌘K)")
            .accessibilityLabel("Clear session")
        }
        ToolbarItem {
            Button {
                openWindow(id: WindowID.rules)
            } label: {
                Label("Rules", systemImage: "wand.and.stars")
            }
            .help("Open Rules (⇧⌘R)")
        }
        ToolbarItem {
            Button {
                openWindow(id: WindowID.setup)
            } label: {
                Label("Setup", systemImage: "checklist")
            }
            .help("Proxy helper, certificate and decoding setup")
        }
    }

    /// First launch: walk through setup once, unless the certificate is already trusted somewhere.
    /// Shown even while the certificate is still loading (that can wait on a Keychain prompt).
    private func checkFirstRun() {
        guard !router.setupSheetSeen, !showingSetup else { return }
        let certificates = model.certificates
        if certificates.status == .ready, certificates.trustedOnMac || !certificates.installedSimulators.isEmpty {
            return
        }
        showingSetup = true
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
            ContentUnavailableView("No request selected", systemImage: "arrow.left.arrow.right",
                                   description: Text("Select a request to see its headers and body."))
        }
    }
}

private struct TrafficTable: View {
    let model: AppModel
    let list: TrafficListModel
    let actions: ExchangeActions
    @Binding var selection: Exchange.ID?
    let resetFilter: () -> Void

    var body: some View {
        ExchangeTableView(
            rows: list.rows,
            generation: list.generation,
            showsRules: list.anyRules,
            selection: $selection,
            actions: actions
        )
        .overlay {
            if list.total == 0 {
                EmptyTrafficView(model: model)
            } else if list.rows.isEmpty {
                ContentUnavailableView {
                    Label("No matching requests", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("\(list.total) requests are hidden by the current filter.")
                } actions: {
                    Button("Show All", action: resetFilter)
                }
            }
        }
    }
}

private struct NoticeBar: View {
    let actions: ExchangeActions

    var body: some View {
        if let notice = actions.notice {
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

// MARK: - Pieces

private struct CaptureStatusView: View {
    let capture: CaptureController

    var body: some View {
        HStack(spacing: 6) {
            switch capture.status {
            case .listening(let port):
                Circle().fill(.green).frame(width: 8, height: 8)
                Text("Listening on 127.0.0.1:\(String(port))")
                    .monospacedDigit()
            case .stopped:
                Circle().fill(.secondary).frame(width: 8, height: 8)
                Text("Not listening")
            case .failed(let message):
                Circle().fill(.red).frame(width: 8, height: 8)
                Text("Can't listen")
                    .help(message)
            }
        }
        .font(.callout)
        .padding(.horizontal, 6)
        .accessibilityElement(children: .combine)
    }
}

private struct FilterBar: View {
    @Binding var filter: TrafficFilter
    let list: TrafficListModel

    private var shown: Int { list.rows.count }
    private var total: Int { list.total }

    var body: some View {
        HStack(spacing: 10) {
            Picker("Show", selection: $filter.kind) {
                ForEach(KindFilter.allCases) { kind in
                    Text(kind.title).tag(kind).help(kind.help)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Picker("Method", selection: $filter.method) {
                Text("Any Method").tag(String?.none)
                Divider()
                ForEach(TrafficFilter.methods, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .labelsHidden()
            .fixedSize()
            .help("Filter by HTTP method")

            Spacer()
            if !filter.isEmpty {
                Button("Reset Filters") { filter = TrafficFilter() }
                    .buttonStyle(.link)
            }
            Text(shown == total ? "\(total) requests" : "\(shown) of \(total)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

private struct StatusBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            let rules = model.rules.enabledRuleCount
            Label(rules == 0 ? "No active rules" : rules == 1 ? "1 active rule" : "\(rules) active rules", systemImage: "wand.and.stars")
                .foregroundStyle(rules > 0 ? .purple : .secondary)
            Label(proxyText, systemImage: "network")
            if model.settings.mcpEnabled {
                Label("Agent access on", systemImage: "sparkles")
            }
            Spacer()
            Text(decodeText)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var proxyText: String {
        switch model.systemProxy.state {
        case .on: "System proxy on"
        case .off, .needsInstall: "System proxy off"
        case .checking, .working: "System proxy…"
        case .failed: "System proxy error"
        }
    }

    private var decodeText: String {
        let policy = model.certificates.policy
        if policy.decodeAll { return "Decoding all HTTPS" }
        return policy.hosts.count == 1 ? "Decoding 1 domain" : "Decoding \(policy.hosts.count) domains"
    }
}

/// Shown before any traffic arrives: how to get some.
private struct EmptyTrafficView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ContentUnavailableView {
            Label("No traffic yet", systemImage: "antenna.radiowaves.left.and.right")
        } description: {
            VStack(spacing: 8) {
                Text("Turn on System Proxy, then install the certificate in your simulator to see HTTPS.")
                if let port = model.capture.port {
                    Text("Or point a client at the proxy: curl -x http://127.0.0.1:\(String(port)) http://example.com")
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                } else if case .failed(let message) = model.capture.status {
                    Text(message).foregroundStyle(.red)
                }
                KeychainWaitNote(certificates: model.certificates)
            }
        } actions: {
            HStack {
                SystemProxyToggle(model: model)
                Button("Open Setup…") { openWindow(id: WindowID.setup) }
            }
        }
    }
}
