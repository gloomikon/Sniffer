import SwiftUI

/// The "Override macOS Proxy" switch. When the helper isn't installed yet, it explains the one admin prompt
/// first; when this build can't install it, it opens the Welcome window, which explains why.
/// `.icon` is the toolbar form: an icon button, tinted while the system proxy points to Sniffer.
struct SystemProxyToggle: View {
    enum Style { case toggle, icon }

    let model: AppModel
    var showsLabel = true
    var style: Style = .toggle

    @State private var confirmingInstall = false
    @State private var showingError = false
    @Environment(\.openWindow) private var openWindow

    private var proxy: SystemProxyController { model.systemProxy }


    var body: some View {
        HStack(spacing: 6) {
            if case .failed(let message) = proxy.state {
                Button {
                    showingError = true
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                }
                .buttonStyle(.borderless)
                .help(message)
                .accessibilityLabel("macOS proxy error")
                .popover(isPresented: $showingError) {
                    ProxyErrorPopover(message: message) {
                        showingError = false
                        Task { await proxy.refresh() }
                    }
                }
            }
            control
            // Not disabled while a flip is applied: dimming it for a split second reads as flicker.
            .disabled(proxy.state == .checking || proxy.state == .working || !model.capture.isListening)
            .help(helpText)
            .accessibilityLabel("Override macOS Proxy")
            .accessibilityValue(proxy.showsOn ? "On" : "Off")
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
            Toggle(isOn: Binding(get: { proxy.showsOn }, set: { _ in flip() })) {
                Text("Override macOS Proxy")
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden(!showsLabel)
        case .icon:
            Button(action: flip) {
                Label("Override macOS Proxy", systemImage: proxy.showsOn ? "network.badge.shield.half.filled" : "network")
            }
            .foregroundStyle(proxy.showsOn ? Color.accentColor : Color.primary)
        }
    }

    private var helpText: String {
        switch proxy.state {
        case .checking: "Checking the proxy helper…"
        case .needsInstall: "Override macOS Proxy: route Mac and Simulator traffic through Sniffer. Needs a one-time helper install."
        case .off: "Override macOS Proxy: route Mac and Simulator traffic through Sniffer"
        case .on(let port): "macOS Proxy overridden: Mac and Simulator traffic goes to Sniffer on port \(port)"
        case .working: "Working…"
        case .failed(let message): message
        }
    }

    private func flip() {
        guard proxy.pendingOn == nil else { return }
        if proxy.state == .needsInstall {
            if HelperInstaller.canInstall {
                confirmingInstall = true
            } else {
                // This build can't install the helper (e.g. a Debug build): the Welcome window says what to do.
                openWindow(id: WindowID.onboarding)
                NSApp.activate()
            }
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
            Text("macOS proxy problem").font(.headline)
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

/// The helper install explanation, shown before the admin password prompt.
enum SetupCopy {
    static let helperInstall = """
    Sniffer installs a small helper that turns the Mac's system proxy on and off. \
    macOS asks for your administrator password once; after that the switch works without prompts. \
    Your current proxy settings are saved and put back when you turn the switch off, quit Sniffer, or if it crashes.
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
