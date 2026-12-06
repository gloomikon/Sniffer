import SnifferCore
import SwiftUI

/// Proxy helper, root certificate (Mac + simulators) and the decode list. Each change happens only on a button press.
struct SetupView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                Text("Four steps. Each one changes your Mac only when you press its button, and each can be undone here.")
                    .foregroundStyle(.secondary)
                KeychainWaitNote(certificates: model.certificates)
            }
            HelperSection(model: model)
            CertificateSection(certificates: model.certificates)
            SimulatorsSection(certificates: model.certificates)
            DecodingSection(certificates: model.certificates, store: model.capture.store)
        }
        .formStyle(.grouped)
        .task {
            await model.systemProxy.refresh()
            await model.certificates.refresh()
        }
    }
}

/// The Setup content in a sheet over the main window on first launch.
struct SetupSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to Sniffer").font(.title2.bold())
                Text("Four steps to see your simulator's traffic, including HTTPS.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            SetupView(model: model)
            Divider()
            HStack {
                Text("You can come back here any time from the toolbar or the Window menu.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 620, height: 720)
    }
}

// MARK: - 1. Helper

private struct HelperSection: View {
    let model: AppModel
    @State private var confirmingUninstall = false

    private var proxy: SystemProxyController { model.systemProxy }

    var body: some View {
        Section {
            Text(SetupCopy.helperInstall)
                .font(.callout)
                .foregroundStyle(.secondary)
            LabeledContent("Status") {
                HStack(spacing: 8) {
                    statusLabel
                    actionButton
                }
            }
            if case .failed(let message) = proxy.state {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if proxy.pacEnabled {
                Label("A proxy auto-config (PAC) file is on for this network. It can send traffic around Sniffer; "
                      + "if requests don't show up, check System Settings → Network → Details → Proxies.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if proxy.isOn || proxy.state == .off || proxy.pendingOn != nil {
                LabeledContent("System proxy") {
                    SystemProxyToggle(model: model, showsLabel: false)
                }
            }
        } header: {
            StepHeader(number: 1, title: "System proxy helper")
        }
        .confirmationDialog("Remove the proxy helper?", isPresented: $confirmingUninstall) {
            Button("Remove Helper", role: .destructive) { Task { await proxy.uninstall() } }
        } message: {
            Text("The system proxy is turned off and your previous settings are restored. You can install the helper again later.")
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch proxy.state {
        case .checking:
            ProgressView().controlSize(.small)
            Text("Checking…").foregroundStyle(.secondary)
        case .working:
            ProgressView().controlSize(.small)
            Text("Working…").foregroundStyle(.secondary)
        case .needsInstall:
            StatusText("Not installed", color: .orange)
        case .off:
            StatusText("Installed · proxy off", color: .green)
        case .on(let port):
            StatusText("Installed · proxy on", color: .green)
                .help("Traffic goes to 127.0.0.1:\(String(port))")
        case .failed:
            StatusText("Problem", color: .red)
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch proxy.state {
        case .needsInstall:
            Button("Install Helper…") { Task { await proxy.install() } }
                .accessibilityLabel("Install proxy helper")
                .accessibilityHint("macOS asks for your administrator password once")
        case .off, .on:
            Button("Remove…") { confirmingUninstall = true }
        case .failed:
            Button("Check Again") { Task { await proxy.refresh() } }
        case .checking, .working:
            EmptyView()
        }
    }
}

// MARK: - 2. Certificate

private struct CertificateSection: View {
    let certificates: CertificateController

    var body: some View {
        Section {
            Text(SetupCopy.certificate)
                .font(.callout)
                .foregroundStyle(.secondary)
            LabeledContent("Certificate") {
                switch certificates.status {
                case .loading:
                    HStack { ProgressView().controlSize(.small); Text("Preparing…").foregroundStyle(.secondary) }
                case .ready:
                    StatusText("Ready", color: .green)
                case .failed(let message):
                    StatusText(message, color: .red)
                }
            }
            LabeledContent {
                HStack(spacing: 8) {
                    if certificates.busy.contains("mac") {
                        ProgressView().controlSize(.small)
                    } else if certificates.trustedOnMac {
                        StatusText("Trusted", color: .green)
                        Button("Remove Trust") { Task { await certificates.untrustOnMac() } }
                    } else {
                        StatusText("Not trusted", color: .secondary)
                        Button("Trust on This Mac…") { Task { await certificates.trustOnMac() } }
                            .disabled(certificates.status != .ready)
                            .accessibilityLabel("Trust Sniffer's certificate on this Mac")
                            .accessibilityHint("macOS asks for your password")
                    }
                }
            } label: {
                Text("This Mac")
                Text("Needed for Mac apps. macOS asks for your password.")
            }
            if let error = certificates.lastError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        } header: {
            StepHeader(number: 2, title: "Root certificate")
        }
    }
}

private struct SimulatorsSection: View {
    let certificates: CertificateController

    private var bootedWithout: Int {
        certificates.simulators.filter { $0.isBooted && !certificates.installedSimulators.contains($0.id) }.count
    }

    var body: some View {
        Section {
            Text(SetupCopy.simulator)
                .font(.callout)
                .foregroundStyle(.secondary)
            if certificates.simulators.isEmpty {
                Text("No booted simulators. Boot one in Xcode or the Simulator app, then press Refresh.")
                    .foregroundStyle(.secondary)
            }
            ForEach(certificates.simulators) { device in
                LabeledContent {
                    HStack(spacing: 8) {
                        if certificates.busy.contains(device.id) {
                            ProgressView().controlSize(.small)
                        } else if certificates.installedSimulators.contains(device.id) {
                            StatusText("Installed", color: .green)
                            Button("Remove") { Task { await certificates.remove(from: device) } }
                        } else {
                            StatusText(device.isBooted ? "Not installed" : "Shut down", color: device.isBooted ? .orange : .secondary)
                            Button("Install") { Task { await certificates.install(on: device) } }
                                .disabled(!device.isBooted || certificates.status != .ready)
                        }
                    }
                } label: {
                    Text(device.name)
                    Text(device.runtime)
                }
            }
            HStack {
                Button("Refresh") { Task { await certificates.refresh() } }
                Spacer()
                Button("Install on All Booted") { Task { await certificates.installOnAllBooted() } }
                    .disabled(bootedWithout == 0 || certificates.status != .ready)
            }
        } header: {
            StepHeader(number: 3, title: "Certificate in simulators")
        }
    }
}

// MARK: - 3. Decoding

private struct DecodingSection: View {
    let certificates: CertificateController
    let store: TrafficStore
    @State private var newHost = ""
    @State private var newExcluded = ""
    @State private var showsExcluded = false
    @State private var justDecoded: String?

    /// Hosts seen in traffic that aren't decoded or excluded: one click to decode.
    private var seenHosts: [String] {
        store.hostCounts
            .filter { entry in
                !certificates.policy.shouldDecode(entry.key)
                    && !certificates.policy.excluded.contains { DecodePolicy.matches(entry.key, pattern: $0) }
            }
            .sorted { $0.value > $1.value }
            .prefix(30)
            .map(\.key)
    }

    var body: some View {
        @Bindable var certificates = certificates
        Section {
            Text(SetupCopy.decoding)
                .font(.callout)
                .foregroundStyle(.secondary)
            Toggle(isOn: $certificates.policy.decodeAll) {
                Text("Decode all domains")
                Text("Except the excluded list. Apps that pin certificates will fail while this is on.")
            }
            if !certificates.policy.decodeAll {
                let seen = seenHosts
                if !seen.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Domains seen so far — click to decode")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        FlowLayout(spacing: 6) {
                            ForEach(seen, id: \.self) { host in
                                Button {
                                    certificates.decode(host: host)
                                    justDecoded = host
                                } label: {
                                    Label(host, systemImage: "plus")
                                        .font(.callout.monospaced())
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel("Decode HTTPS for \(host)")
                            }
                        }
                    }
                }
                if let justDecoded {
                    Label("Decoding HTTPS for \(justDecoded). Repeat the request in your app to see it decoded.", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                }
                HostList(title: "Decoded domains", hosts: $certificates.policy.hosts, newHost: $newHost,
                         empty: "No domains yet. Add one, click a domain above, or use “Decode HTTPS for …” on a request.")
            }
            DisclosureGroup("Never decoded (\(certificates.policy.excluded.count))", isExpanded: $showsExcluded) {
                HostList(title: "Never decoded", hosts: $certificates.policy.excluded, newHost: $newExcluded, empty: "Nothing excluded.")
                if certificates.policy.excluded != DecodePolicy.appleDomains {
                    Button("Restore Apple Defaults") { certificates.policy.excluded = DecodePolicy.appleDomains }
                }
            }
        } header: {
            StepHeader(number: 4, title: "HTTPS decoding")
        }
    }
}

/// Wraps its children onto new lines, like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                y += lineHeight + spacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(maxX, width), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += lineHeight + spacing
                x = bounds.minX
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

private struct HostList: View {
    let title: String
    @Binding var hosts: [String]
    @Binding var newHost: String
    let empty: String

    var body: some View {
        if hosts.isEmpty {
            Text(empty).foregroundStyle(.secondary)
        }
        ForEach(hosts, id: \.self) { host in
            HStack {
                Text(host).font(.body.monospaced())
                Spacer()
                Button {
                    hosts.removeAll { $0 == host }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(host)")
            }
        }
        HStack {
            TextField(title, text: $newHost, prompt: Text("api.example.com or *.example.com"))
                .labelsHidden()
                .onSubmit(add)
            Button("Add", action: add)
                .disabled(normalized.isEmpty)
        }
    }

    private var normalized: String {
        newHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func add() {
        let host = normalized
        guard !host.isEmpty else { return }
        if !hosts.contains(host) { hosts.append(host) }
        newHost = ""
    }
}

// MARK: - Shared bits

private struct StepHeader: View {
    let number: Int
    let title: String
    var subtitle: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(String(number))
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Color.accentColor, in: .circle)
                .accessibilityHidden(true)
            Text(title)
            if let subtitle {
                Text(subtitle).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number): \(title)")
    }
}

private struct StatusText: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(text).foregroundStyle(.secondary)
        }
    }
}
