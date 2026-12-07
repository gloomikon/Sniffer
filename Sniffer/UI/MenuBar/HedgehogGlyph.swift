import AppKit

/// Sniffer's menu-bar glyph: hedgehog "A" (head in profile, solid spines), a template image tinted by the menu bar.
/// Source bitmap: `MenuBarHedgehog` in the asset catalog (design/menubar-hedgehog.png).
/// Full strength while the system proxy routes traffic through Sniffer, dimmed while it doesn't.
nonisolated enum HedgehogGlyph {
    /// Points. The menu bar is 24 pt tall; 16 pt of glyph height matches SF Symbols at the default size.
    static let size = NSSize(width: 22, height: 16)

    static func image(filled: Bool) -> NSImage {
        let source = NSImage(named: "MenuBarHedgehog")
        let image = NSImage(size: size, flipped: false) { rect in
            guard let source else { return false }
            let aspect = source.size.width / max(source.size.height, 1)
            var target = rect
            if rect.width / rect.height > aspect {
                target.size.width = rect.height * aspect
                target.origin.x = (rect.width - target.width) / 2
            } else {
                target.size.height = rect.width / aspect
                target.origin.y = (rect.height - target.height) / 2
            }
            source.draw(in: target, from: .zero, operation: .sourceOver, fraction: filled ? 1 : 0.5)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = filled ? "Sniffer, macOS proxy overridden" : "Sniffer"
        return image
    }
}
