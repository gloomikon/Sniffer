import AppKit

/// Trial app icons the owner can switch between at runtime (Settings → General) to see them in the Dock.
/// Only the running app's Dock icon changes; Finder keeps the bundled AppIcon.
enum DockIcon {
    /// Asset names without the `AltIcon` prefix. Empty string = the bundled AppIcon.
    static let choices = ["", "Blue", "BlueGradient", "BlueFrame", "BlueGlow", "Azure", "BlueGloss", "Slate", "Yellow", "Sand", "Sage", "Terracotta", "Charcoal"]

    static func image(_ name: String) -> NSImage? {
        name.isEmpty ? nil : NSImage(named: "AltIcon\(name)")
    }

    static func apply(_ name: String) {
        // nil restores the bundle's icon.
        NSApp.applicationIconImage = image(name)
    }
}
