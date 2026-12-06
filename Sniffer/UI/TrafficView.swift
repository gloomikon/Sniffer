import SnifferCore
import SwiftUI

/// Bare milestone-1 window: status line, request table, request/response detail.
/// The full design (sidebar, filters, rules) comes in later milestones.
struct TrafficView: View {
    let capture: CaptureController
    @State private var selection: Exchange.ID?

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                statusBar
                Divider()
                ExchangeTable(exchanges: capture.store.exchanges, selection: $selection)
            }
            .frame(minHeight: 220)

            ExchangeDetail(exchange: selection.flatMap { capture.store.exchange(id: $0) })
                .frame(minHeight: 180)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            switch capture.status {
            case .listening(let port):
                Circle().fill(.green).frame(width: 8, height: 8)
                Text("Listening on 127.0.0.1:\(port)")
                    .monospacedDigit()
            case .stopped:
                Circle().fill(.secondary).frame(width: 8, height: 8)
                Text("Stopped")
            case .failed(let message):
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(message)
            }
            Spacer()
            Text("\(capture.store.exchanges.count) requests")
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Button("Clear") { capture.store.clear(); selection = nil }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct ExchangeTable: View {
    let exchanges: [Exchange]
    @Binding var selection: Exchange.ID?

    var body: some View {
        Table(exchanges, selection: $selection) {
            TableColumn("#") { Text(String($0.id)).foregroundStyle(.secondary).monospacedDigit() }
                .width(min: 36, ideal: 44, max: 70)
            TableColumn("Method") { Text($0.method).fontDesign(.monospaced) }
                .width(min: 56, ideal: 68, max: 90)
            TableColumn("Status") { exchange in
                Text(ExchangeFormatting.status(exchange))
                    .foregroundStyle(statusColor(exchange))
                    .monospacedDigit()
            }
            .width(min: 50, ideal: 60, max: 80)
            TableColumn("URL") { Text($0.url).lineLimit(1).truncationMode(.middle).fontDesign(.monospaced) }
            TableColumn("Duration") { Text(ExchangeFormatting.duration($0)).monospacedDigit() }
                .width(min: 60, ideal: 70, max: 90)
            TableColumn("Size") { Text(ExchangeFormatting.size($0)).monospacedDigit() }
                .width(min: 60, ideal: 70, max: 90)
        }
    }

    private func statusColor(_ exchange: Exchange) -> Color {
        if case .failed = exchange.state { return .red }
        guard let code = exchange.statusCode else { return .secondary }
        switch code {
        case 500...: return .red
        case 400..<500: return .orange
        case 300..<400: return .secondary
        default: return .green
        }
    }
}

private struct ExchangeDetail: View {
    let exchange: Exchange?

    var body: some View {
        if let exchange {
            HSplitView {
                pane(
                    title: "Request",
                    head: "\(exchange.method) \(exchange.url)",
                    headers: exchange.requestHeaders,
                    body: exchange.requestBody,
                    key: "\(exchange.id)-req"
                )
                pane(
                    title: "Response",
                    head: responseHead(exchange),
                    headers: exchange.responseHeaders,
                    body: exchange.responseBody,
                    key: "\(exchange.id)-res"
                )
            }
        } else {
            ContentUnavailableView("No request selected", systemImage: "arrow.left.arrow.right", description: Text("Point a client at the proxy, for example:\ncurl -x http://127.0.0.1:\(ProxyServer.defaultPort) http://example.com"))
        }
    }

    private func responseHead(_ exchange: Exchange) -> String {
        if exchange.kind == .tunnel {
            return "HTTPS tunnel — not decoded. \(exchange.bytesUp) B up, \(exchange.bytesDown) B down."
        }
        if case .failed(let reason) = exchange.state { return "Failed: \(reason)" }
        return exchange.statusCode.map { "Status \($0)" } ?? "Waiting for response…"
    }

    private func pane(title: String, head: String, headers: [Header], body: SnifferCore.Body, key: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                Text(head).fontDesign(.monospaced)
                if !headers.isEmpty {
                    Text(ExchangeFormatting.headers(headers))
                        .fontDesign(.monospaced)
                        .foregroundStyle(.secondary)
                }
                if body.totalSize > 0 {
                    Divider()
                    FormattedBody(content: body, key: key)
                        .id(key)
                }
            }
            .font(.callout)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(minWidth: 280)
    }
}

/// Formats a body off the main actor, once per body state, so big JSON doesn't stall the window.
private struct FormattedBody: View {
    let content: SnifferCore.Body
    let key: String
    @State private var text: String?

    var body: some View {
        Group {
            if let text {
                Text(text).fontDesign(.monospaced)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: "\(key)-\(content.totalSize)-\(content.data.count)") {
            let captured = content
            let formatted = await Task.detached(priority: .userInitiated) {
                ExchangeFormatting.body(captured)
            }.value
            guard !Task.isCancelled else { return }
            text = formatted
        }
    }
}
