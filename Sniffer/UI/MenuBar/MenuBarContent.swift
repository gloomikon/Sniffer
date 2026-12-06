import SwiftUI

/// The menu-bar menu: capture state, system proxy switch, rules, windows, quit.
struct MenuBarContent: View {
    let model: AppModel
    let router: AppRouter
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        switch model.capture.status {
        case .listening(let port):
            Text("Listening on 127.0.0.1:\(String(port))")
        case .stopped:
            Text("Not listening")
        case .failed(let message):
            Text("Can't listen: \(message)")
        }
        Text(model.capture.store.exchanges.count == 1 ? "1 request" : "\(model.capture.store.exchanges.count) requests")

        Divider()

        proxyItem

        Divider()

        let rules = model.rules.enabledRuleCount
        Text(rules == 0 ? "No active rules" : rules == 1 ? "1 active rule" : "\(rules) active rules")
        if rules > 0 {
            Button("Turn Off All Rules") {
                let on = model.rules.folders.filter(\.enabled)
                router.foldersTurnedOff = on.map(\.id)
                for folder in on { model.rules.setFolderEnabled(folder, false) }
            }
        } else if !router.foldersTurnedOff.isEmpty {
            Button("Turn Rules Back On") {
                for folder in model.rules.folders where router.foldersTurnedOff.contains(folder.id) {
                    model.rules.setFolderEnabled(folder, true)
                }
                router.foldersTurnedOff = []
            }
        }

        Divider()

        Button("Open Sniffer") { open(WindowID.main) }
        Button("Rules…") { open(WindowID.rules) }
        Button("SSL Proxying List…") { open(WindowID.sslProxyingList) }
        Button("Simulator Certificates…") { open(WindowID.simulatorCertificates) }
        SettingsLink { Text("Settings…") }

        Divider()

        Button("Quit Sniffer") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    @ViewBuilder
    private var proxyItem: some View {
        switch model.systemProxy.state {
        case .needsInstall:
            Button("Install Helper…") { open(WindowID.onboarding) }
        case .checking, .working:
            Text("System Proxy: working…")
        case .failed(let message):
            Text("System Proxy: \(message)")
            Button("Check Again") { Task { await model.systemProxy.refresh() } }
        case .on, .off:
            Toggle("System Proxy", isOn: Binding(
                get: { model.systemProxy.isOn },
                set: { _ in Task { await model.toggleSystemProxy() } }
            ))
            .disabled(!model.capture.isListening)
        }
    }

    private func open(_ id: String) {
        openWindow(id: id)
        NSApp.activate()
    }
}

/// Menu-bar icon: the hedgehog, filled while the system proxy routes traffic through Sniffer.
struct MenuBarLabel: View {
    let model: AppModel

    private static let off = HedgehogGlyph.image(filled: false)
    private static let on = HedgehogGlyph.image(filled: true)

    var body: some View {
        Image(nsImage: model.systemProxy.isOn ? Self.on : Self.off)
            .accessibilityLabel(model.systemProxy.isOn ? "Sniffer, system proxy on" : "Sniffer")
    }
}
