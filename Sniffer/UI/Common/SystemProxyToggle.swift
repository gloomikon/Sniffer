import SwiftUI

/// The System Proxy switch. When the helper isn't installed yet, it explains the one admin prompt first.
/// `.icon` is the toolbar form: an icon button, tinted while the system proxy points to Sniffer.
struct SystemProxyToggle: View {
    enum Style { case toggle, icon }

    let model: AppModel
    var showsLabel = true
    var style: Style = .toggle

    @State private var confirmingInstall = false
    @State private var showingError = false

    private var proxy: SystemProxyController { model.systemProxy }

    private var isBusy: Bool {
        proxy.state == .working || proxy.state == .checking
    }

    var body: some View {
        HStack(spacing: 6) {
            if isBusy {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Working")
            }
            if case .failed(let message) = proxy.state {
                Button {
                    showingError = true
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                }
                .buttonStyle(.borderless)
                .help(message)
                .accessibilityLabel("System proxy error")
                .popover(isPresented: $showingError) {
                    ProxyErrorPopover(message: message) {
                        showingError = false
                        Task { await proxy.refresh() }
                    }
                }
            }
            control
            .disabled(isBusy || !model.capture.isListening)
            .help(helpText)
            .accessibilityLabel("System Proxy")
            .accessibilityValue(proxy.isOn ? "On" : "Off")
            .accessibilityHint(helpText)
        }
        .alert("Install the proxy helper?", isPresented: $confirmingInstall) {
            Button("Install") { install() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(SetupCopy.helperInstall)
        }
    }

    @ViewBuilder
    private var control: some View {
        switch style {
        case .toggle:
            Toggle(isOn: Binding(get: { proxy.isOn }, set: { _ in flip() })) {
                Text("System Proxy")
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden(!showsLabel)
        case .icon:
            Button(action: flip) {
                Label("System Proxy", systemImage: proxy.isOn ? "network.badge.shield.half.filled" : "network")
            }
            .foregroundStyle(proxy.isOn ? Color.accentColor : Color.primary)
        }
    }

    private var helpText: String {
        switch proxy.state {
        case .checking: "Checking the proxy helper…"
        case .needsInstall: "Route Mac and Simulator traffic through Sniffer. Needs a one-time helper install."
        case .off: "Route Mac and Simulator traffic through Sniffer"
        case .on(let port): "The Mac's system proxy points to Sniffer on port \(port)"
        case .working: "Working…"
        case .failed(let message): message
        }
    }

    private func flip() {
        if proxy.state == .needsInstall {
            confirmingInstall = true
            return
        }
        Task { await model.toggleSystemProxy() }
    }

    private func install() {
        Task {
            await proxy.install()
            if proxy.state == .off {
                await model.toggleSystemProxy()
            }
        }
    }
}

private struct ProxyErrorPopover: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("System proxy problem").font(.headline)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button("Check Again", action: retry)
        }
        .padding()
        .frame(width: 300)
    }
}

private extension View {
    @ViewBuilder
    func labelsHidden(_ hidden: Bool) -> some View {
        if hidden { labelsHidden() } else { self }
    }
}

/// Explanations shared by the toggle, the Setup window and the first-run sheet.
enum SetupCopy {
    static let helperInstall = """
    Sniffer installs a small helper that turns the Mac's system proxy on and off. \
    macOS asks for your administrator password once; after that the switch works without prompts. \
    Your current proxy settings are saved and put back when you turn the switch off, quit Sniffer, or if it crashes.
    """

    static let certificate = """
    Sniffer made this root certificate on this Mac to read HTTPS traffic of the domains you choose. \
    Its private key is stored in your login Keychain and never leaves this Mac.
    """

    static let simulator = """
    Simulator apps go through the Mac's proxy, but they trust only their own certificate store. \
    Install the certificate once per simulator to decode its HTTPS traffic.
    """

    static let decoding = """
    Sniffer decodes HTTPS only for the domains listed here; everything else passes through encrypted. \
    Excluded domains (Apple services that pin their certificates) are never decoded.
    """
}

/// Appears when the certificate has been loading for over 2 s: macOS is showing a Keychain password prompt.
struct KeychainWaitNote: View {
    let certificates: CertificateController
    @State private var slow = false

    var body: some View {
        Group {
            if slow, certificates.status == .loading {
                Label {
                    Text("Waiting for Keychain: macOS asks for your login password so this build can use Sniffer's certificate key. Click Always Allow.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "key.fill")
                }
                .font(.callout)
                .foregroundStyle(.orange)
            }
        }
        .task(id: certificates.status == .loading) {
            slow = false
            guard certificates.status == .loading else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { slow = true }
        }
    }
}
