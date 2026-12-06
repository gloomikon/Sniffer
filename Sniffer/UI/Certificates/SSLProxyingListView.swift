import SnifferCore
import SwiftUI

/// Tools → SSL Proxying List…: which HTTPS traffic Sniffer decodes. Include hosts and apps, or everything,
/// minus the Exclude list (services that pin their certificates).
struct SSLProxyingListView: View {
    let certificates: CertificateController
    /// Captured traffic, to show app names next to bundle IDs and paths.
    let traffic: TrafficStore

    private enum Tab: Hashable { case include, exclude }
    @State private var tab = Tab.include
    /// `Client.decodeKey` → app name, for listed apps seen in the captured traffic.
    @State private var appNames: [String: String] = [:]

    var body: some View {
        @Bindable var certificates = certificates
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $certificates.policy.decodeAll) {
                    Text("Enable SSL Proxying for all domains")
                }
                Text(certificates.policy.decodeAll
                     ? "Every HTTPS host is decoded except the Exclude list. Apps that pin their certificates will fail to connect."
                     : "Only hosts and apps in the Include list are decoded; everything else passes through encrypted.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Picker("List", selection: $tab) {
                    Text("Include").tag(Tab.include)
                    Text("Exclude").tag(Tab.exclude)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(16)

            Divider()

            switch tab {
            case .include:
                HSplitView {
                    PatternList(
                        title: "Hosts",
                        items: $certificates.policy.hosts,
                        prompt: "api.example.com or *.example.com",
                        empty: "No hosts. Add one, or use \"Enable only this domain\" on a request.",
                        normalize: { $0.lowercased() }
                    )
                    .frame(minWidth: 260)
                    PatternList(
                        title: "Apps",
                        items: $certificates.policy.apps,
                        prompt: "Bundle ID or executable path",
                        empty: "No apps. Every host an app in this list talks to is decoded.",
                        normalize: { $0 },
                        detail: { appNames[$0] }
                    )
                    .frame(minWidth: 220)
                    .task(id: certificates.policy.apps) { appNames = knownAppNames(for: certificates.policy.apps) }
                }
                .disabled(certificates.policy.decodeAll)
                .opacity(certificates.policy.decodeAll ? 0.5 : 1)
            case .exclude:
                VStack(alignment: .leading, spacing: 0) {
                    PatternList(
                        title: "Never decoded",
                        items: $certificates.policy.excluded,
                        prompt: "*.example.com",
                        empty: "Nothing excluded.",
                        normalize: { $0.lowercased() }
                    )
                    if certificates.policy.excluded != DecodePolicy.appleDomains {
                        Button("Restore Apple Defaults") { certificates.policy.excluded = DecodePolicy.appleDomains }
                            .padding([.horizontal, .bottom], 12)
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
    }

    /// Names of the listed apps found in the captured traffic, newest capture first.
    private func knownAppNames(for keys: [String]) -> [String: String] {
        var wanted = Set(keys)
        var names: [String: String] = [:]
        for exchange in traffic.exchanges.reversed() where !wanted.isEmpty {
            guard let client = exchange.client, wanted.contains(client.decodeKey) else { continue }
            names[client.decodeKey] = client.appName
            wanted.remove(client.decodeKey)
        }
        return names
    }
}

/// An editable list of patterns: a table with − buttons, and an add field below.
private struct PatternList: View {
    let title: String
    @Binding var items: [String]
    let prompt: String
    let empty: String
    let normalize: (String) -> String
    /// Secondary text after an item, e.g. the app name for a bundle ID.
    var detail: (String) -> String? = { _ in nil }
    @State private var newItem = ""
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)
            List(selection: $selection) {
                ForEach(items, id: \.self) { item in
                    HStack(spacing: 6) {
                        Text(item)
                            .font(.body.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let detail = detail(item), detail != item {
                            Text(detail).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .help(item)
                    .contextMenu {
                        Button("Remove") { remove(item) }
                    }
                }
            }
            .overlay {
                if items.isEmpty {
                    Text(empty)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .onDeleteCommand { if let selection { remove(selection) } }
            HStack(spacing: 6) {
                Button {
                    if let selection { remove(selection) }
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(selection == nil)
                .accessibilityLabel("Remove selected from \(title)")
                TextField(title, text: $newItem, prompt: Text(prompt))
                    .labelsHidden()
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(cleaned.isEmpty)
            }
            .controlSize(.small)
            .padding(10)
        }
    }

    private var cleaned: String {
        normalize(newItem.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func add() {
        let item = cleaned
        guard !item.isEmpty else { return }
        if !items.contains(item) { items.append(item) }
        newItem = ""
    }

    private func remove(_ item: String) {
        items.removeAll { $0 == item }
        if selection == item { selection = nil }
    }
}
