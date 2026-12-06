import AppKit
import SnifferRules

/// Double-clicking a `.snifferrules` file (or dropping it on the Dock icon) opens the import sheet.
/// Nothing is imported until the owner confirms; the rules then arrive switched off.
extension AppDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        let archives = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == RuleArchive.fileExtension }
        guard !archives.isEmpty else { return }
        RulesMenu.open(archives, model: model)
    }
}
