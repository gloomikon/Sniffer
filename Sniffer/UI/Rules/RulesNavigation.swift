import AppKit
import Observation
import SnifferRules
import SwiftUI
import UniformTypeIdentifiers

/// Shared state of the Rules window that menus and the app delegate can drive:
/// which kind of rules it shows, and archives waiting to be imported.
///
/// Menus call the static functions in `RulesMenu`; `RulesToolsMenuItems` is a ready-made set of
/// buttons for a "Tools" menu.
@Observable
final class RulesNavigation {
    static let shared = RulesNavigation()

    /// Quick filter of the Rules window; `nil` = all kinds.
    var kindFilter: RuleKind?
    /// Text filter of the Rules window.
    var searchText = ""
    /// An archive read and checked, waiting for the import sheet of the Rules window.
    var pendingImport: ArchiveImportRequest?
    /// Set while the Rules window is on screen.
    var rulesWindowVisible = false

    /// Opens SwiftUI windows from AppKit code (file opening). Registered by any view that has one.
    @ObservationIgnored private(set) var openWindow: OpenWindowAction?

    func register(_ action: OpenWindowAction) {
        openWindow = action
    }
}

/// A checked archive and where it came from.
struct ArchiveImportRequest: Identifiable {
    let id = UUID()
    let url: URL
    let contents: RuleArchive.Contents
}

extension UTType {
    /// `.snifferrules`: a folder of rules (a ZIP), declared in project.yml.
    static let snifferRules = UTType(exportedAs: RuleArchive.uniformTypeIdentifier, conformingTo: .zip)
}

/// Entry points for menus (Tools → Map Local…, Import Rules…) and the app delegate.
enum RulesMenu {
    /// Opens the Rules window filtered to one kind (`nil` = all rules).
    static func show(_ kind: RuleKind?, openWindow: OpenWindowAction) {
        RulesNavigation.shared.register(openWindow)
        RulesNavigation.shared.kindFilter = kind
        openWindow(id: WindowID.rules)
    }

    /// Asks for a `.snifferrules` file, checks it and shows the import sheet in the Rules window.
    static func importRules(model: AppModel, openWindow: OpenWindowAction) {
        RulesNavigation.shared.register(openWindow)
        let panel = NSOpenPanel()
        panel.title = "Import Rules"
        panel.prompt = "Import"
        panel.message = "Choose a .snifferrules file exported from Sniffer."
        panel.allowedContentTypes = [.snifferRules, .zip]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open([url], model: model)
    }

    /// Opens archives (from Finder, the Dock or the Import panel). Nothing is imported until the
    /// owner confirms in the import sheet; rules arrive switched off.
    static func open(_ urls: [URL], model: AppModel) {
        for url in urls where url.isFileURL {
            Task {
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try RulesController.readArchive(at: url) }
                }.value
                switch result {
                case .success(let contents):
                    present(ArchiveImportRequest(url: url, contents: contents), model: model)
                case .failure(let error):
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "“\(url.lastPathComponent)” can't be imported"
                    alert.informativeText = String(describing: error)
                    alert.runModal()
                }
            }
        }
    }

    private static func present(_ request: ArchiveImportRequest, model: AppModel) {
        let nav = RulesNavigation.shared
        if nav.rulesWindowVisible {
            nav.pendingImport = request
            NSApp.activate()
        } else if let openWindow = nav.openWindow {
            nav.pendingImport = request
            openWindow(id: WindowID.rules)
            NSApp.activate()
        } else {
            ArchiveImportPanel.show(request, model: model)
        }
    }
}

/// Buttons for a "Tools" menu: one per rule kind, all rules, and import.
///
/// ```swift
/// CommandMenu("Tools") { RulesToolsMenuItems(model: model) }
/// ```
struct RulesToolsMenuItems: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Map Local…") { RulesMenu.show(.mapLocal, openWindow: openWindow) }
            .keyboardShortcut("l", modifiers: [.command, .option])
        Button("Map Remote…") { RulesMenu.show(.mapRemote, openWindow: openWindow) }
            .keyboardShortcut("r", modifiers: [.command, .option])
        Button("Block List…") { RulesMenu.show(.block, openWindow: openWindow) }
            .keyboardShortcut("b", modifiers: [.command, .option])
        Button("Scripting…") { RulesMenu.show(.script, openWindow: openWindow) }
            .keyboardShortcut("j", modifiers: [.command, .option])
        Divider()
        Button("All Rules…") { RulesMenu.show(nil, openWindow: openWindow) }
        Button("Import Rules…") { RulesMenu.importRules(model: model, openWindow: openWindow) }
    }
}

/// Hosts the import flow in its own window when the Rules window can't be opened from AppKit.
enum ArchiveImportPanel {
    /// Open panels, released when they close.
    private static var open: [ObjectIdentifier: (NSWindow, Closer)] = [:]

    private final class Closer: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            ArchiveImportPanel.open[ObjectIdentifier(window)] = nil
        }
    }

    static func show(_ request: ArchiveImportRequest, model: AppModel) {
        weak var window: NSWindow?
        let view = ArchiveImportFlow(request: request, rules: model.rules) {
            window?.close()
        }
        let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
        panel.title = "Import Rules"
        panel.styleMask = [.titled, .closable, .resizable]
        panel.isReleasedWhenClosed = false
        panel.setContentSize(NSSize(width: 640, height: 560))
        panel.center()
        let closer = Closer()
        panel.delegate = closer
        window = panel
        open[ObjectIdentifier(panel)] = (panel, closer)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
