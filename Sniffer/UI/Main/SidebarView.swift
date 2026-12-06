import SnifferCore
import SwiftUI

/// All traffic, pinned domains, apps (by client), domains (by host), with counts.
struct SidebarView: View {
    let store: TrafficStore
    let actions: ExchangeActions
    @Binding var selection: SidebarItem

    private var pins: PinStore { actions.pins }

    private var clients: [SourceCount] {
        store.clientCounts
            .map { SourceCount(name: $0.key, count: $0.value) }
            .sorted { ($0.name ?? "\u{10FFFF}").localizedStandardCompare($1.name ?? "\u{10FFFF}") == .orderedAscending }
    }

    private var hosts: [SourceCount] {
        store.hostCounts.map { SourceCount(name: $0.key, count: $0.value) }.sorted { ($0.name ?? "") < ($1.name ?? "") }
    }

    private func pinnedCount(_ pattern: String) -> Int {
        store.hostCounts.reduce(0) { DecodePolicy.matches($1.key, pattern: pattern) ? $0 + $1.value : $0 }
    }

    @State private var sourceFilter = ""
    @State private var addingPin = false
    @State private var newPin = ""

    var body: some View {
        List(selection: Binding(get: { selection }, set: { selection = $0 ?? .all })) {
            Label {
                HStack {
                    Text("All Traffic")
                    Spacer()
                    count(store.exchanges.count)
                }
            } icon: {
                Image(systemName: "tray.full")
            }
            .frame(height: Self.rowHeight)
            .tag(Optional(SidebarItem.all))

            Section {
                ForEach(pins.hosts, id: \.self) { host in
                    row(host, icon: "pin", count: pinnedCount(host))
                        .tag(Optional(SidebarItem.pinned(host)))
                        .contextMenu {
                            Button("Unpin \(host)") {
                                if selection == .pinned(host) { selection = .all }
                                pins.unpin(host)
                            }
                        }
                }
                // A row, not a header button: controls in section headers and rows of mixed heights make
                // the outline view re-measure inside SwiftUI's diff (AppKit's reentrancy warning).
                Button {
                    newPin = ""
                    addingPin = true
                } label: {
                    Label(pins.hosts.isEmpty ? "Pin a Domain…" : "Pin Another…", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .frame(height: Self.rowHeight)
                .help("Pin a domain (api.example.com or *.example.com). You can also right-click a domain below.")
            } header: {
                Text("Pinned")
            }

            Section("Apps") {
                ForEach(filtered(clients), id: \.name) { client in
                    row(client.name ?? "Unknown app", icon: icon(for: client.name), count: client.count)
                        .tag(Optional(SidebarItem.client(client.name)))
                        .contextMenu {
                            if let name = client.name {
                                Button("Decode All HTTPS from \(name)") { actions.decodeAll(from: name) }
                                    .disabled(actions.undecodedHosts(of: name).isEmpty)
                            }
                        }
                }
            }

            Section("Domains") {
                ForEach(filtered(hosts), id: \.name) { host in
                    let name = host.name ?? ""
                    row(name, icon: "globe", count: host.count)
                        .tag(Optional(SidebarItem.host(name)))
                        .contextMenu {
                            Button(pins.isPinned(name) ? "Unpin \(name)" : "Pin \(name)") { pins.toggle(name) }
                            if actions.isDecodedByList(name) {
                                Button("Stop Decoding \(name)") { actions.stopDecoding(host: name) }
                            } else if actions.canDecode(name) {
                                Button("Decode HTTPS for \(name)") { actions.decode(host: name) }
                            }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.defaultMinListRowHeight, Self.rowHeight)
        .safeAreaInset(edge: .bottom) {
            TextField("Filter sources", text: $sourceFilter)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .padding(8)
        }
        .alert("Pin a domain", isPresented: $addingPin) {
            TextField("api.example.com or *.example.com", text: $newPin)
            Button("Pin") { pins.pin(newPin) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Pinned domains stay at the top of the sidebar.")
        }
    }

    private func filtered(_ items: [SourceCount]) -> [SourceCount] {
        let query = sourceFilter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return items }
        return items.filter { ($0.name ?? "unknown").lowercased().contains(query) }
    }

    private func icon(for client: String?) -> String {
        guard let client else { return "questionmark.app" }
        return client.contains("→") ? "iphone" : "macwindow"
    }

    static let rowHeight: CGFloat = 22

    private func row(_ title: String, icon: String, count value: Int) -> some View {
        Label {
            HStack {
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer()
                count(value)
            }
        } icon: {
            Image(systemName: icon)
        }
        .frame(height: Self.rowHeight)
        .help(title)
    }

    private func count(_ value: Int) -> some View {
        Text("\(value)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}
