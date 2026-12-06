import AppKit
import SnifferCore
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
            CommandGroup(replacing: .help) {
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

        Window("Setup", id: WindowID.setup) {
            SetupView(model: model)
                .frame(minWidth: 560, minHeight: 520)
        }
        .defaultSize(width: 640, height: 760)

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

/// The Capture menu: system proxy, clear, and actions on the selected request.
private struct CaptureCommands: Commands {
    let model: AppModel
    @FocusedValue(\.selectedExchangeID) private var selectedID
    @FocusedValue(\.exchangeActions) private var actions

    private var selected: Exchange? {
        selectedID.flatMap { model.capture.store.exchange(id: $0) }
    }

    var body: some Commands {
        CommandMenu("Capture") {
            Button(model.systemProxy.isOn ? "Turn Off System Proxy" : "Turn On System Proxy") {
                Task { await model.toggleSystemProxy() }
            }
            .disabled(!model.capture.isListening || (model.systemProxy.state != .off && !model.systemProxy.isOn))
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

private struct OpenWindowButton: View {
    let title: String
    let id: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) { openWindow(id: id) }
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
