import AppKit
import SnifferCore
import SnifferRules
import Synchronization
import SwiftUI

@main
struct SnifferApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The delegate owns the one AppModel, so quitting can always restore the system proxy.
        let model = appDelegate.model

        Window("Sniffer", id: WindowID.main) {
            MainView(model: model, pins: appDelegate.pins, router: appDelegate.router)
                .frame(minWidth: 760, minHeight: 560)
                .environment(appDelegate.router)
                .environment(appDelegate.pins)
                .task { await model.start() }
        }
        .defaultSize(width: 1320, height: 860)
        .commands {
            CaptureCommands(model: model)
            CertificateCommands(certificates: model.certificates)
            ToolsCommands(model: model)
            CommandGroup(replacing: .help) {
                OpenWindowButton(title: "Welcome to Sniffer", id: WindowID.onboarding)
                OpenWindowButton(title: "Scripting Help", id: WindowID.scriptingHelp)
            }
        }

        Window("Rules", id: WindowID.rules) {
            RulesWindow(model: model)
                .frame(minWidth: 860, minHeight: 560)
                .environment(appDelegate.router)
                .environment(appDelegate.pins)
        }
        .defaultSize(width: 1100, height: 780)
        .keyboardShortcut("r", modifiers: [.command, .shift])

        Window("Welcome to Sniffer", id: WindowID.onboarding) {
            OnboardingView(model: model)
                .environment(appDelegate.router)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.center)

        Window("Simulator Certificates", id: WindowID.simulatorCertificates) {
            SimulatorCertificatesView(certificates: model.certificates)
        }
        .defaultSize(width: 720, height: 460)

        Window("Android Certificates", id: WindowID.androidCertificates) {
            AndroidCertificatesView(certificates: model.certificates, port: model.capture.port ?? model.settings.port)
        }
        .defaultSize(width: 640, height: 720)

        Window("SSL Proxying List", id: WindowID.sslProxyingList) {
            SSLProxyingListView(certificates: model.certificates, traffic: model.capture.store)
        }
        .defaultSize(width: 640, height: 520)

        Window("Scripting Help", id: WindowID.scriptingHelp) {
            ScriptingHelpView()
                .frame(minWidth: 520, minHeight: 400)
        }
        .defaultSize(width: 760, height: 720)

        Settings {
            SettingsView(model: model)
        }

        MenuBarExtra {
            MenuBarContent(model: model, router: appDelegate.router)
        } label: {
            MenuBarLabel(model: model)
        }
    }
}

/// The Capture menu: clear, and actions on the selected request.
private struct CaptureCommands: Commands {
    let model: AppModel
    @FocusedValue(\.selectedExchangeID) private var selectedID
    @FocusedValue(\.exchangeActions) private var actions

    private var selected: Exchange? {
        selectedID.flatMap { model.capture.store.exchange(id: $0) }
    }

    var body: some Commands {
        CommandMenu("Capture") {
            Button("Clear Session") { model.capture.store.clear() }
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("Copy as cURL") {
                if let selected { actions?.copyCurl(selected) }
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(selected?.kind != .http)
            Button("Copy URL") {
                if let selected { actions?.copyURL(selected) }
            }
            .disabled(selected == nil)
            Divider()
            Button("New Map Local from Selected Response…") {
                if let selected { actions?.createMapLocal(from: selected) }
            }
            .disabled(selected?.kind != .http || selected?.statusCode == nil)
            Button("New Script from Selected Request…") {
                if let selected { actions?.createScript(from: selected) }
            }
            .disabled(selected?.kind != .http)
        }
    }
}

/// The Certificate menu: the root CA on this Mac, in simulators, and as a file.
private struct CertificateCommands: Commands {
    let certificates: CertificateController

    var body: some Commands {
        CommandMenu("Certificate") {
            Button("Install Certificate on this Mac…") { Task { await trustOnMac() } }
                .disabled(certificates.status != .ready || certificates.trustedOnMac || certificates.busy.contains("mac"))
            Menu("Install Certificate on iOS") {
                OpenWindowButton(title: "Simulators…", id: WindowID.simulatorCertificates)
            }
            Menu("Install Certificate on Android") {
                OpenWindowButton(title: "Devices & Emulators…", id: WindowID.androidCertificates)
            }
            Divider()
            Button("Export Certificate…") { exportCertificate() }
                .disabled(certificates.status != .ready)
            Divider()
            Button("Remove Certificate from this Mac") { confirmRemoveFromMac() }
                .disabled(!certificates.trustedOnMac || certificates.busy.contains("mac"))
        }
    }

    private func trustOnMac() async {
        certificates.lastError = nil
        await certificates.trustOnMac()
        if let error = certificates.lastError {
            showAlert("Couldn't install the certificate on this Mac", error)
        } else if certificates.trustedOnMac {
            showAlert("Certificate installed", "Mac apps now accept Sniffer's certificate for the domains you decode. Remove it any time from the Certificate menu.", style: .informational)
        }
    }

    private func exportCertificate() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Sniffer Root CA.pem"
        panel.allowedContentTypes = [.init(filenameExtension: "pem") ?? .data]
        panel.message = "The certificate only (no private key). Install it on a device to decode its HTTPS through Sniffer."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try certificates.exportCertificate(to: url)
        } catch {
            showAlert("Couldn't export the certificate", error.localizedDescription)
        }
    }

    private func confirmRemoveFromMac() {
        let alert = NSAlert()
        alert.messageText = "Remove Sniffer's certificate from this Mac?"
        alert.informativeText = "Mac apps will stop accepting decoded HTTPS. Simulators keep their own copy. macOS may ask for your password."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            certificates.lastError = nil
            await certificates.untrustOnMac()
            if let error = certificates.lastError { showAlert("Couldn't remove the certificate", error) }
        }
    }

    private func showAlert(_ title: String, _ message: String, style: NSAlert.Style = .warning) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

/// The Tools menu: the macOS proxy override, decode list and rules.
private struct ToolsCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Tools") {
            OverrideProxyMenuItem(model: model)
            Divider()
            OpenWindowButton(title: "SSL Proxying List…", id: WindowID.sslProxyingList)
            Divider()
            RulesToolsMenuItems(model: model)
        }
    }
}

/// "Override macOS Proxy" with a checkmark while the Mac's proxy points to Sniffer. Without the helper
/// it opens the Welcome window, which installs it or says why it can't.
private struct OverrideProxyMenuItem: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var proxy: SystemProxyController { model.systemProxy }

    var body: some View {
        Toggle("Override macOS Proxy", isOn: Binding(
            get: { proxy.showsOn },
            set: { _ in flip() }
        ))
        .keyboardShortcut("o", modifiers: [.command, .option])
        .disabled(!model.capture.isListening || proxy.pendingOn != nil || proxy.state == .checking || proxy.state == .working)
    }

    private func flip() {
        switch proxy.state {
        case .needsInstall:
            openWindow(id: WindowID.onboarding)
            NSApp.activate()
        default:
            Task { await model.toggleSystemProxy() }
        }
    }
}

private struct OpenWindowButton: View {
    let title: String
    let id: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            openWindow(id: id)
            NSApp.activate()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let router = AppRouter()
    let pins = PinStore()

    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        DockIcon.apply(model.settings.dockIcon)
        Task { await model.start() }
    }

    /// The menu-bar item keeps Sniffer running with no windows open.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Put the Mac's proxy settings back before quitting. Nothing may keep the app open for long:
    /// after 5 s it replies anyway, and if the app is still running at 8 s (main thread stuck on a Keychain
    /// prompt or a hung call) a background timer exits. The helper also restores the proxy when our connection drops.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        Task {
            await model.prepareForQuit()
            replyToTerminate()
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            replyToTerminate()
        }
        // Still running 8 s after Quit means the main thread is stuck or termination stalled: leave anyway.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 8) { exit(0) }
        return .terminateLater
    }

    private let replied = QuitFlag()

    private func replyToTerminate() {
        guard !replied.withLock({ flag in defer { flag = true }; return flag }) else { return }
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}

/// Shared between the main actor and the background quit timer.
nonisolated final class QuitFlag: Sendable {
    private let value = Mutex(false)

    func withLock<T>(_ body: (inout Bool) -> T) -> T {
        value.withLock { body(&$0) }
    }
}
