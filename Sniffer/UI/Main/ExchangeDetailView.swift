import SnifferCore
import SwiftUI

/// Bottom half of the main window: summary bar, then request | response.
struct ExchangeDetailView: View {
    let exchange: Exchange
    let actions: ExchangeActions

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                MessagePane(side: .request, exchange: exchange, actions: actions)
                    .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                MessagePane(side: .response, exchange: exchange, actions: actions)
                    .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(exchange.method)
                .font(.callout.monospaced().weight(.semibold))
                .foregroundStyle(Color(nsColor: ExchangeTableView.Coordinator.methodColor(exchange.method)))
            Text(ExchangeFormatting.status(exchange))
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color(nsColor: ExchangeTableView.Coordinator.statusColor(exchange)))
            Text(exchange.url)
                .font(.callout.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(exchange.url)
            if let client = exchange.client?.displayName {
                Text(client)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            ForEach(exchange.appliedRules, id: \.self) { Badge(text: $0, color: .purple) }
            Spacer(minLength: 8)
            Button("Copy URL") { actions.copyURL(exchange) }
            Button("Copy as cURL") { actions.copyCurl(exchange) }
                .disabled(exchange.kind != .http)
                .help("Copy as cURL (⇧⌘C)")
            Menu("New Rule") {
                Button("Map Local from This Response…") { actions.createMapLocal(from: exchange) }
                    .disabled(exchange.kind != .http || exchange.statusCode == nil)
                Button("Script from This Request…") { actions.createScript(from: exchange) }
                    .disabled(exchange.kind != .http)
            }
            .fixedSize()
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

enum MessageSide: String {
    case request, response
}

private enum MessageTab: String, CaseIterable, Identifiable {
    case headers = "Headers"
    case body = "Body"
    case raw = "Raw"
    var id: Self { self }
}

private struct MessagePane: View {
    let side: MessageSide
    let exchange: Exchange
    let actions: ExchangeActions

    @AppStorage private var tab: MessageTab

    init(side: MessageSide, exchange: Exchange, actions: ExchangeActions) {
        self.side = side
        self.exchange = exchange
        self.actions = actions
        _tab = AppStorage(wrappedValue: side == .request ? .headers : .body, "detailTab.\(side.rawValue)")
    }

    private var headers: [Header] { side == .request ? exchange.requestHeaders : exchange.responseHeaders }
    private var messageBody: SnifferCore.Body { side == .request ? exchange.requestBody : exchange.responseBody }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(side == .request ? "Request" : "Response")
                    .font(.headline)
                Spacer()
                if showsTabs {
                    Picker("View", selection: $tab) {
                        ForEach(MessageTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Button {
                        if let text = RuleDrafts.decodedText(messageBody, headers: headers) { Pasteboard.copy(text) }
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .disabled(messageBody.totalSize == 0)
                    .help("Copy body")
                    .accessibilityLabel("Copy \(side.rawValue) body")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var showsTabs: Bool {
        exchange.kind == .http && (side == .request || exchange.statusCode != nil)
    }

    @ViewBuilder
    private var content: some View {
        if exchange.kind == .tunnel {
            if side == .request {
                TunnelInfo(exchange: exchange)
            } else {
                TunnelState(exchange: exchange, actions: actions)
            }
        } else if side == .response, exchange.statusCode == nil {
            if case .failed(let reason) = exchange.state {
                ContentUnavailableView {
                    Label("Request failed", systemImage: "xmark.octagon")
                } description: {
                    Text(reason).textSelection(.enabled)
                }
            } else {
                ProgressView("Waiting for the response…")
                    .controlSize(.small)
            }
        } else {
            switch tab {
            case .headers:
                HeadersView(side: side, exchange: exchange)
            case .body:
                BodyView(message: messageBody, headers: headers, key: "\(exchange.id)-\(side.rawValue)")
            case .raw:
                RawView(side: side, exchange: exchange)
            }
        }
    }
}

// MARK: - Headers

private struct HeadersView: View {
    let side: MessageSide
    let exchange: Exchange

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if side == .request {
                    section("Request line", rows: [("Method", exchange.method), ("URL", exchange.url)])
                } else if let code = exchange.statusCode {
                    section("Status", rows: [("Status", "\(code) \(HTTPURLResponse.localizedString(forStatusCode: code).capitalized)"),
                                             ("Duration", ExchangeFormatting.duration(exchange))])
                }
                section("Headers", rows: headers.map { ($0.name, $0.value) }, empty: "No headers")
                if side == .request {
                    let query = ExchangeFormatting.queryItems(exchange)
                    if !query.isEmpty {
                        section("Query", rows: query.map { ($0.name, $0.value ?? "") })
                    }
                }
                let cookies = self.cookies
                if !cookies.isEmpty {
                    section("Cookies", rows: cookies)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
    }

    private var headers: [Header] { side == .request ? exchange.requestHeaders : exchange.responseHeaders }

    private var cookies: [(String, String)] {
        if side == .request {
            return headers.filter { $0.name.caseInsensitiveCompare("Cookie") == .orderedSame }
                .flatMap { $0.value.split(separator: ";") }
                .map { pair in
                    let parts = pair.split(separator: "=", maxSplits: 1)
                    return (String(parts.first ?? "").trimmingCharacters(in: .whitespaces),
                            parts.count > 1 ? String(parts[1]) : "")
                }
        }
        return headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame }
            .map { line in
                // "name=value; Path=/; HttpOnly" → name, "value; Path=/; HttpOnly"
                let parts = line.value.split(separator: "=", maxSplits: 1)
                return (String(parts.first ?? "").trimmingCharacters(in: .whitespaces),
                        parts.count > 1 ? String(parts[1]) : "")
            }
    }

    private func section(_ title: String, rows: [(String, String)], empty: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            if rows.isEmpty, let empty {
                Text(empty).font(.callout).foregroundStyle(.tertiary)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        Text(row.0)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                            .gridColumnAlignment(.trailing)
                        HeaderValue(name: row.0, value: row.1)
                    }
                }
            }
        }
    }
}

// MARK: - Raw

private struct RawView: View {
    let side: MessageSide
    let exchange: Exchange
    @State private var text = ""

    var body: some View {
        CodeTextView(text, accessibilityLabel: "Raw \(side.rawValue)")
            .task(id: "\(exchange.id)-\(side.rawValue)-\(bodySize)-\(exchange.statusCode ?? 0)") {
                let exchange = exchange
                let side = side
                text = await Task.detached(priority: .userInitiated) {
                    let head = side == .request ? ExchangeFormatting.rawRequestHead(exchange) : ExchangeFormatting.rawResponseHead(exchange)
                    let body = side == .request ? exchange.requestBody : exchange.responseBody
                    let headers = side == .request ? exchange.requestHeaders : exchange.responseHeaders
                    let presentation = BodyFormatter.present(body, headers: headers)
                    let bodyText: String
                    switch presentation {
                    case .empty: bodyText = ""
                    case .json(let text, _, _), .text(let text, _): bodyText = text
                    case .image(_, let description, _): bodyText = "[Image: \(description)]"
                    case .binary(_, _): bodyText = "[Binary body, \(BodyFormatter.format(body.totalSize))]"
                    }
                    return bodyText.isEmpty ? head : head + "\n\n" + bodyText
                }.value
            }
    }

    private var bodySize: Int {
        side == .request ? exchange.requestBody.totalSize : exchange.responseBody.totalSize
    }
}

// MARK: - Tunnels

private struct TunnelInfo: View {
    let exchange: Exchange

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CONNECT \(exchange.host):\(exchange.port)")
                .font(.callout.monospaced())
                .textSelection(.enabled)
            Text("Sent \(BodyFormatter.format(exchange.bytesUp)), received \(BodyFormatter.format(exchange.bytesDown)) of encrypted data.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let client = exchange.client {
                Text("Opened by \(client.displayName)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TunnelState: View {
    let exchange: Exchange
    let actions: ExchangeActions
    @Environment(\.openWindow) private var openWindow

    private var failure: String? {
        if case .failed(let reason) = exchange.state { return reason }
        return nil
    }

    private var isTLSFailure: Bool {
        guard let failure else { return false }
        let lower = failure.lowercased()
        return lower.contains("tls") || lower.contains("certificate") || lower.contains("handshake")
    }

    var body: some View {
        if let failure, isTLSFailure {
            ContentUnavailableView {
                Label("HTTPS decoding failed", systemImage: "lock.trianglebadge.exclamationmark")
            } description: {
                VStack(spacing: 6) {
                    Text(failure).textSelection(.enabled)
                    Text("Install Sniffer's certificate in this simulator (or trust it on this Mac), then retry the request. Apps that pin their certificates can't be decoded; stop decoding this domain for them.")
                        .foregroundStyle(.secondary)
                }
            } actions: {
                HStack {
                    Button("Install Certificate…") { openWindow(id: WindowID.simulatorCertificates) }
                    if actions.isDecodedByList(exchange.host) {
                        Button("Stop Decoding \(exchange.host)") { actions.stopDecoding(host: exchange.host) }
                    }
                }
            }
        } else if let failure {
            ContentUnavailableView {
                Label("Connection failed", systemImage: "xmark.octagon")
            } description: {
                Text(failure).textSelection(.enabled)
            }
        } else if actions.certificates.policy.shouldDecode(exchange.host) {
            ContentUnavailableView {
                Label("Decoding is on", systemImage: "lock.open")
            } description: {
                Text("This connection was opened before decoding was turned on for \(exchange.host). Repeat the request in your app to see it decoded.")
            }
        } else {
            ContentUnavailableView {
                Label("Not decoded", systemImage: "lock")
            } description: {
                Text("HTTPS for \(exchange.host) passes through encrypted, so only the host and byte counts are known.")
            } actions: {
                if actions.canDecode(exchange.host) {
                    HStack {
                        Button("Decode HTTPS for \(exchange.host)") { actions.decode(host: exchange.host) }
                            .buttonStyle(.borderedProminent)
                        if let client = exchange.client?.displayName, actions.undecodedHosts(of: client).count > 1 {
                            Button("Decode All HTTPS from \(client.components(separatedBy: " → ").last ?? client)") {
                                actions.decodeAll(from: client)
                            }
                        }
                    }
                    .disabled(actions.certificates.status != .ready)
                } else {
                    Text("\(exchange.host) is on the excluded list.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// A header value: six lines, then "Show All"; right-click to copy.
private struct HeaderValue: View {
    let name: String
    let value: String
    @State private var expanded = false

    private var isLong: Bool { value.count > 400 || value.filter(\.isNewline).count > 5 }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.callout.monospaced())
                .lineLimit(expanded ? nil : 6)
            if isLong {
                Button(expanded ? "Show Less" : "Show All") { expanded.toggle() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Button("Copy Value") { Pasteboard.copy(value) }
            Button("Copy “\(name): …”") { Pasteboard.copy("\(name): \(value)") }
            if isLong {
                Button(expanded ? "Collapse" : "Expand") { expanded.toggle() }
            }
        }
    }
}
