import SnifferCore
import SwiftUI

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettings(model: model)
                    .frame(height: 480)
            }
            Tab("Agent", systemImage: "sparkles") {
                AgentSettings(model: model)
                    .frame(height: 600)
            }
        }
        .frame(width: 540)
    }
}

private struct GeneralSettings: View {
    let model: AppModel
    @State private var portText = ""
    @State private var applying = false
    @State private var confirmingHelperRemoval = false

    private var parsedPort: Int? {
        Int(portText.trimmingCharacters(in: .whitespaces)).flatMap { (1024...65535).contains($0) ? $0 : nil }
    }

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle(isOn: $settings.autoOverrideSystemProxy) {
                    Text("Override macOS Proxy when Sniffer starts")
                    Text(systemProxyNote)
                }
                .disabled(model.systemProxy.state == .needsInstall && !settings.autoOverrideSystemProxy)
                LabeledContent("Proxy helper") {
                    HStack {
                        Text(helperStatus).foregroundStyle(.secondary)
                        Button("Remove Helper…") { confirmingHelperRemoval = true }
                            .disabled(!helperOnDisk
                                      || model.systemProxy.state == .working
                                      || model.systemProxy.state == .checking)
                    }
                }
                .confirmationDialog("Remove the proxy helper?", isPresented: $confirmingHelperRemoval) {
                    Button("Remove Helper", role: .destructive) { Task { await model.systemProxy.uninstall() } }
                } message: {
                    Text("Your previous proxy settings come back first. If the helper was installed for an older build, "
                        + "macOS asks for the administrator password. "
                        + "To use Sniffer's system proxy again, install the helper from the Welcome window.")
                }
                if case .failed(let message) = model.systemProxy.state {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            Section {
                LabeledContent("Proxy port") {
                    HStack {
                        TextField("Port", text: $portText, prompt: Text(String(ProxyServer.defaultPort)))
                            .labelsHidden()
                            .frame(width: 80)
                            .monospacedDigit()
                            .onSubmit(apply)
                        Button("Apply", action: apply)
                            .disabled(parsedPort == nil || parsedPort == model.capture.port || applying)
                            .accessibilityLabel("Apply proxy port")
                        if applying { ProgressView().controlSize(.small) }
                    }
                }
                if let error = model.portChangeError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if !portText.isEmpty, parsedPort == nil {
                    Text("Use a port between 1024 and 65535.")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                switch model.capture.status {
                case .listening(let port):
                    Text("Listening on 127.0.0.1:\(String(port)). If macOS Proxy is overridden, it follows the new port.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                case .stopped:
                    Text("Not listening.").font(.callout).foregroundStyle(.secondary)
                case .failed(let message):
                    Text(message).font(.callout).foregroundStyle(.red)
                }
            }
            Section("App icon (trial)") {
                IconPicker(selection: Bindable(model.settings).dockIcon)
                Text("Changes the Dock icon while Sniffer runs.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { portText = String(model.settings.port) }
    }

    /// A helper from an older build still sits on disk even when it refuses this build (state `.needsInstall`).
    private var helperOnDisk: Bool {
        FileManager.default.fileExists(atPath: HelperConstants.installedBinaryPath)
    }

    private var helperStatus: String {
        switch model.systemProxy.state {
        case .checking: "Checking…"
        case .needsInstall: helperOnDisk ? "Installed for another build" : "Not installed"
        case .off: "Installed · proxy off"
        case .on: "Installed · proxy on"
        case .working: "Working…"
        case .failed: "Error"
        }
    }

    private var systemProxyNote: String {
        if model.systemProxy.state == .needsInstall {
            return HelperInstaller.canInstall
                ? "Needs the proxy helper: Help → Welcome to Sniffer installs it."
                : "Needs the installed app: run make install."
        }
        return "Your previous proxy settings come back when Sniffer quits."
    }

    private func apply() {
        guard let port = parsedPort else { return }
        applying = true
        Task {
            await model.changePort(to: port)
            applying = false
        }
    }
}

private struct AgentSettings: View {
    let model: AppModel
    @State private var client: AgentClient = .claudeCode

    private var serverPath: String {
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/sniffer-mcp").path
        return FileManager.default.fileExists(atPath: binary) ? binary : "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"
    }

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle(isOn: $settings.mcpEnabled) {
                    Text("Let coding agents use Sniffer (MCP)")
                    Text("An agent can read captured traffic and create rules through a local socket. Nothing listens on the network.")
                }
                .onChange(of: settings.mcpEnabled) { model.applyMCP() }
                LabeledContent("Status") {
                    if let failure = model.mcp.failure {
                        Text(failure).foregroundStyle(.red).textSelection(.enabled)
                    } else if model.mcp.isRunning {
                        Label("Listening for agents", systemImage: "circle.fill")
                            .labelStyle(StatusDotLabelStyle(color: .green))
                    } else {
                        Label("Off", systemImage: "circle.fill")
                            .labelStyle(StatusDotLabelStyle(color: .secondary))
                    }
                }
            }
            Section("Privacy") {
                Toggle(isOn: $settings.mcpRevealSecrets) {
                    Text("Reveal secrets to the agent")
                    Text("Off: Authorization, Cookie, Set-Cookie and token-like values are masked before the agent sees them. Turns itself off when Sniffer quits.")
                }
                Toggle(isOn: $settings.mcpMaskIPAddresses) {
                    Text("Mask IP addresses")
                    Text("Public IPv4 addresses and fields such as ip, geo_ip or X-Forwarded-For. Private and loopback addresses stay readable.")
                }
                .disabled(settings.mcpRevealSecrets)
                Toggle(isOn: $settings.mcpMaskPathTokens) {
                    Text("Mask tokens in URL paths")
                    Text("Long random-looking path segments, such as signed video or CDN links.")
                }
                .disabled(settings.mcpRevealSecrets)
                if settings.mcpRevealSecrets {
                    Label("Everything the agent reads is sent to its model provider, including tokens and cookies.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Toggle(isOn: $settings.agentMayEnableRules) {
                    Text("Agent may turn rules on")
                    Text("Off: rules an agent creates or edits stay off until you enable them in Rules.")
                }
            }
            .disabled(!settings.mcpEnabled)
            Section("Connect an Agent") {
                if !settings.mcpEnabled {
                    Text("Turn on agent access above first.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Text("Sniffer's MCP server is a stdio program. Any MCP client can run it:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                CopyableSnippet(text: serverPath, help: "Copy server path")
                Picker("Client", selection: $client) {
                    ForEach(AgentClient.allCases) { Text($0.title).tag($0) }
                }
                Text(client.hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                CopyableSnippet(text: client.snippet(path: serverPath), help: "Copy")
            }
            .opacity(settings.mcpEnabled ? 1 : 0.45)
        }
        .formStyle(.grouped)
    }
}

/// MCP clients with a known setup command; `.json` covers the rest (Cursor, Windsurf, Zed, …).
private enum AgentClient: String, CaseIterable, Identifiable {
    case claudeCode, codex, gemini, json

    var id: Self { self }

    var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .gemini: "Gemini CLI"
        case .json: "Other (JSON)"
        }
    }

    var hint: String {
        switch self {
        case .claudeCode, .codex, .gemini: "Run this once in Terminal:"
        case .json: "Add this to the client's MCP config (Cursor: ~/.cursor/mcp.json; others use the same shape):"
        }
    }

    func snippet(path: String) -> String {
        switch self {
        case .claudeCode: "claude mcp add sniffer -- \"\(path)\""
        case .codex: "codex mcp add sniffer -- \"\(path)\""
        case .gemini: "gemini mcp add sniffer \"\(path)\""
        case .json:
            """
            {
              "mcpServers": {
                "sniffer": { "command": "\(path)" }
              }
            }
            """
        }
    }
}

private struct CopyableSnippet: View {
    let text: String
    let help: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top) {
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Pasteboard.copy(text)
                copied = true
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
        }
        .onChange(of: text) { copied = false }
    }
}

private struct IconPicker: View {
    @Binding var selection: String

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(62), spacing: 6), count: 7), spacing: 6) {
            ForEach(DockIcon.choices, id: \.self) { name in
                Button {
                    selection = name
                    DockIcon.apply(name)
                } label: {
                    Image(nsImage: DockIcon.image(name) ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                        .resizable()
                        .frame(width: 56, height: 56)
                        .padding(3)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(selection == name ? Color.accentColor : .clear, lineWidth: 2)
                        )
                }
                .buttonStyle(.plain)
                .help(name.isEmpty ? "Default" : name)
                .accessibilityLabel(name.isEmpty ? "Default icon" : "\(name) icon")
            }
        }
    }
}

private struct StatusDotLabelStyle: LabelStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
                .font(.system(size: 7))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            configuration.title
        }
    }
}
