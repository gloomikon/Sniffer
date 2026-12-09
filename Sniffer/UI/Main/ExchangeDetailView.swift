import SnifferCore
import SwiftUI

/// Bottom half of the main window: a summary line (method, status, URL), then Request | Response.
struct ExchangeDetailView: View {
    let exchange: Exchange
    let actions: ExchangeActions
    @AppStorage("detailSplit") private var split = 0.5

    var body: some View {
        VStack(spacing: 0) {
            DetailHeader(exchange: exchange, actions: actions)
            Divider()
            ResizableSplit(axis: .horizontal, fraction: $split, minFirst: 260, minSecond: 260) {
                MessagePane(side: .request, exchange: exchange, actions: actions)
            } second: {
                MessagePane(side: .response, exchange: exchange, actions: actions)
            }
        }
    }
}

/// `CONNECT` `200 OK` https://host/path, then rule badges and a menu with the request actions.
private struct DetailHeader: View {
    let exchange: Exchange
    let actions: ExchangeActions

    var body: some View {
        HStack(spacing: 6) {
            Pill(text: exchange.method, tone: .neutral)
            let (status, tone) = statusPill
            Pill(text: status, tone: tone)
            URLText(url: exchange.url)
                .padding(.leading, 4)
            ForEach(exchange.appliedRules, id: \.self) { Badge(text: $0, color: .purple) }
            Spacer(minLength: 8)
            Menu {
                Button("Copy URL") { actions.copyURL(exchange) }
                Button("Copy as cURL") { actions.copyCurl(exchange) }
                    .disabled(exchange.kind != .http)
                Divider()
                Button("Map Local from This Response…") { actions.createMapLocal(from: exchange) }
                    .disabled(exchange.kind != .http || exchange.statusCode == nil)
                Button("Script from This Request…") { actions.createScript(from: exchange) }
                    .disabled(exchange.kind != .http)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Copy as cURL, Map Local, Script")
            .accessibilityLabel("Request actions")
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    /// "200 OK", "Active", "Failed": tunnels show 200 once the server answered CONNECT.
    private var statusPill: (String, BadgeCell.Tone) {
        let (text, tone) = ExchangeTableView.Coordinator.statusBadge(exchange)
        if let code = Int(text) {
            let reason = code == 200 ? "OK" : HTTPURLResponse.localizedString(forStatusCode: code).capitalized
            return ("\(code) \(reason)", tone)
        }
        return (text, tone)
    }
}

/// A capsule like the table badges, a little larger.
struct Pill: View {
    let text: String
    let tone: BadgeCell.Tone

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .lineLimit(1)
            .foregroundStyle(Color(nsColor: tone.foreground))
            .padding(.horizontal, 9)
            .frame(height: 20)
            .background(Color(nsColor: tone.background), in: .capsule)
            .overlay(Capsule().strokeBorder(Color(nsColor: tone.foreground).opacity(0.25)))
    }
}

/// `https://` grey, host in the accent color, path in the normal color.
private struct URLText: View {
    let url: String

    var body: some View {
        Text(attributed)
            .font(.system(size: 13, design: .monospaced))
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .help(url)
    }

    private var attributed: AttributedString {
        guard let schemeEnd = url.range(of: "://") else { return AttributedString(url) }
        let scheme = String(url[..<schemeEnd.upperBound])
        let rest = url[schemeEnd.upperBound...]
        let hostEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? rest.endIndex
        var result = AttributedString(scheme)
        result.foregroundColor = .secondary
        var host = AttributedString(String(rest[..<hostEnd]))
        host.foregroundColor = .accentColor
        result += host
        result += AttributedString(String(rest[hostEnd...]))
        return result
    }
}

enum MessageSide: String {
    case request, response
}

private enum MessageTab: String, CaseIterable, Identifiable {
    case header = "Header"
    case query = "Query"
    case cookies = "Cookies"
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
        _tab = AppStorage(wrappedValue: side == .request ? .header : .body, "detailTab.v2.\(side.rawValue)")
    }

    private var headers: [Header] { side == .request ? exchange.requestHeaders : exchange.responseHeaders }
    private var messageBody: SnifferCore.Body { side == .request ? exchange.requestBody : exchange.responseBody }

    /// The response of an encrypted tunnel (or of a request still waiting) has nothing to tab through.
    private var showsTabs: Bool {
        side == .request || (exchange.kind == .http && exchange.statusCode != nil)
    }

    private var tabs: [MessageTab] {
        var tabs: [MessageTab] = [.header]
        if side == .request { tabs.append(.query) }
        if !cookies.isEmpty { tabs.append(.cookies) }
        tabs += [.body, .raw]
        return tabs
    }

    private var current: MessageTab { tabs.contains(tab) ? tab : .header }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(side == .request ? "Request" : "Response")
                    .font(.system(size: 13, weight: .semibold))
                if showsTabs {
                    HStack(spacing: 10) {
                        ForEach(tabs) { item in
                            Button(item.rawValue) { tab = item }
                                .buttonStyle(.plain)
                                .font(.system(size: 13))
                                .foregroundStyle(item == current ? Color.accentColor : Color.secondary)
                                .accessibilityAddTraits(item == current ? .isSelected : [])
                        }
                    }
                }
                Spacer()
                if showsTabs {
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
            .padding(.horizontal, 10)
            .frame(height: 32)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var content: some View {
        if side == .response, exchange.kind == .tunnel {
            TunnelResponse(exchange: exchange, actions: actions)
                .id(exchange.id)
        } else if side == .response, exchange.statusCode == nil {
            if case .failed(let reason) = exchange.state {
                QuietMessage(title: "Request failed", detail: reason, symbol: "xmark.octagon")
            } else {
                ProgressView("Waiting for the response…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            switch current {
            case .header:
                KeyValueTable(rows: headers.map { ($0.name, $0.value) }, empty: "No headers")
            case .query:
                KeyValueTable(rows: ExchangeFormatting.queryItems(exchange).map { ($0.name, $0.value ?? "") }, empty: "No query")
            case .cookies:
                KeyValueTable(rows: cookies, empty: "No cookies")
            case .body:
                BodyView(message: messageBody, headers: headers, key: "\(exchange.id)-\(side.rawValue)")
            case .raw:
                RawView(side: side, exchange: exchange)
            }
        }
    }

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
}

// MARK: - Key | Value

/// Two columns, monospaced, like a header inspector: Key | Value.
private struct KeyValueTable: View {
    let rows: [(String, String)]
    let empty: String
    @AppStorage("keyColumnWidth") private var keyWidth = 220.0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Key").frame(width: keyWidth, alignment: .leading)
                Divider().frame(height: 14)
                Text("Value").padding(.leading, 8)
                Spacer()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            Divider()
            if rows.isEmpty {
                Text(empty)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text(row.0)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(width: keyWidth, alignment: .leading)
                                    .help(row.0)
                                HeaderValue(name: row.0, value: row.1)
                                    .padding(.leading, 9)
                            }
                            .font(.system(size: 12, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                        }
                    }
                    .textSelection(.enabled)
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

// MARK: - Raw

private struct RawView: View {
    let side: MessageSide
    let exchange: Exchange
    @State private var text = ""
    @State private var search = TextSearch()

    var body: some View {
        VStack(spacing: 0) {
            TextSearchField(search: search, prompt: "Search raw \(side.rawValue)")
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            CodeTextView(text, search: search, accessibilityLabel: "Raw \(side.rawValue)")
        }
            .task(id: "\(exchange.id)-\(side.rawValue)-\(bodySize)-\(exchange.statusCode ?? 0)") {
                let exchange = exchange
                let side = side
                text = await Task.detached(priority: .userInitiated) {
                    if exchange.kind == .tunnel {
                        var lines = ["CONNECT \(exchange.host):\(exchange.port) HTTP/1.1"]
                        lines += exchange.requestHeaders.map { "\($0.name): \($0.value)" }
                        return lines.joined(separator: "\n")
                    }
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
                    case .multipart(let parts, _): bodyText = BodyFormatter.multipartSummary(parts)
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

/// A centered, quiet note (no big empty-state artwork).
struct QuietMessage: View {
    let title: String
    var detail: String?
    var symbol: String?

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The response side of an encrypted tunnel: why there's nothing to show and how to decode it.
private struct TunnelResponse: View {
    let exchange: Exchange
    let actions: ExchangeActions
    /// Set after "Enable all domains from …", so the hint shows even before the policy reflects it.
    @State private var enabledApp = false

    private var failure: String? {
        if case .failed(let reason) = exchange.state { return reason }
        return nil
    }

    private var isTLSFailure: Bool {
        guard let failure else { return false }
        let lower = failure.lowercased()
        return lower.contains("tls") || lower.contains("certificate") || lower.contains("handshake")
    }

    private var certificateReady: Bool { actions.certificates.status == .ready }

    var body: some View {
        if let failure, isTLSFailure {
            QuietMessage(
                title: "SSL Handshake Failed",
                detail: failure + "\n\nInstall Sniffer's certificate on this simulator (or trust it on this Mac), then repeat the request. "
                    + "Apps that pin their certificates can't be decoded: turn SSL Proxying off for this domain.",
                symbol: "lock.trianglebadge.exclamationmark"
            )
            .overlay(alignment: .bottom) {
                HStack {
                    Button("Install Certificate…") { actions.openWindow?(id: WindowID.simulatorCertificates) }
                    if actions.isDecodedByList(exchange.host) {
                        Button("Disable SSL Proxying for \(exchange.host)") { actions.stopDecoding(host: exchange.host) }
                    } else if !actions.isExcluded(exchange.host),
                              actions.isDecodedWithoutExactEntry(exchange.host, client: exchange.client) {
                        // Decoded through an app, a wildcard or "all domains": only excluding the host stops it.
                        Button("Exclude \(exchange.host) from SSL Proxying") { actions.exclude(host: exchange.host) }
                    }
                }
                .padding(.bottom, 24)
            }
        } else if let failure {
            QuietMessage(title: "Connection Failed", detail: failure, symbol: "xmark.octagon")
        } else {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "lock")
                    Text("HTTPS Response")
                }
                .font(.system(size: 17, weight: .regular))
                Text("This HTTPS response is encrypted.\nEnable SSL Proxying to see the content.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 6)
                if isEnabled {
                    Label {
                        Text("SSL Proxying is on for \(exchange.host). New requests to it will be decoded; this connection was opened before and stays encrypted.")
                            .multilineTextAlignment(.center)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 380)
                } else if actions.isExcluded(exchange.host) {
                    Text("\(exchange.host) is on the SSL Proxying exclude list: its apps pin their certificates.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                } else {
                    Button("Enable only this domain (⌥↩)") { actions.decode(host: exchange.host) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .option)
                        .disabled(!certificateReady)
                    if let client = exchange.client {
                        Text("or")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Enable all domains from \u{201C}\(client.appName)\u{201D}") {
                            actions.decode(app: client)
                            enabledApp = true
                        }
                        .disabled(!certificateReady)
                    }
                    switch actions.certificates.status {
                    case .loading:
                        ProgressView("Loading Sniffer's certificate…")
                            .controlSize(.small)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .failed(let message):
                        Text("Sniffer's certificate isn't available: \(message)")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 380)
                        Button("Try Again") { Task { await actions.certificates.load() } }
                            .controlSize(.small)
                    case .ready:
                        EmptyView()
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var isEnabled: Bool {
        enabledApp || actions.certificates.policy.shouldDecode(host: exchange.host, client: exchange.client)
    }
}
