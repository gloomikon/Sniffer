import AppKit
import SnifferCore

/// Real app icons for captured clients, cached by executable path.
/// Mac apps: the icon of the `.app` bundle that contains the executable. Simulator apps: the iOS bundle's
/// own icon files when present. Daemons and command-line tools: the generic Unix executable icon.
enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    static let generic: NSImage = {
        let image = NSWorkspace.shared.icon(for: .unixExecutable)
        image.size = NSSize(width: 16, height: 16)
        return image
    }()

    static let unknown: NSImage = {
        let image = NSImage(systemSymbolName: "questionmark.app.dashed", accessibilityDescription: "Unknown app") ?? NSImage()
        image.size = NSSize(width: 16, height: 16)
        return image
    }()

    /// Bitmaps are drawn in one appearance: start over when Light/Dark changes (icons have dark variants).
    private static var cachedAppearance: NSAppearance.Name?

    static func icon(for client: Client?) -> NSImage {
        guard let client else { return unknown }
        let path = client.executablePath
        let appearance = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        if appearance != cachedAppearance {
            cache.removeAll()
            cachedAppearance = appearance
        }
        if let cached = cache[path] { return cached }
        let image = rasterized(load(path) ?? generic)
        cache[path] = image
        return image
    }

    /// A plain 16 pt bitmap (32 px). Icons from NSWorkspace are lazy icon-service images: every assignment
    /// to a table cell's image view re-resolved them, which showed up in scrolling profiles.
    private static func rasterized(_ image: NSImage) -> NSImage {
        let pixels = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else {
            image.size = NSSize(width: 16, height: 16)
            return image
        }
        rep.size = NSSize(width: 16, height: 16)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        let draw = { image.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16), from: .zero, operation: .copy, fraction: 1) }
        if let appearance = NSApp?.effectiveAppearance { appearance.performAsCurrentDrawingAppearance(draw) } else { draw() }
        NSGraphicsContext.restoreGraphicsState()
        let bitmap = NSImage(size: NSSize(width: 16, height: 16))
        bitmap.addRepresentation(rep)
        return bitmap
    }

    /// Walks up from the executable to every enclosing `.app`, innermost first.
    private static func load(_ path: String) -> NSImage? {
        guard !path.isEmpty else { return nil }
        var candidates: [URL] = []
        var url = URL(fileURLWithPath: path)
        while url.pathComponents.count > 1 {
            if url.pathExtension == "app" { candidates.append(url) }
            url.deleteLastPathComponent()
        }
        for bundle in candidates {
            if let icon = iOSIcon(bundle) { return icon }
            if hasMacIcon(bundle) { return NSWorkspace.shared.icon(forFile: bundle.path) }
        }
        // An app bundle without an icon of its own (nested helpers): use the outermost app's.
        if let outer = candidates.last { return NSWorkspace.shared.icon(forFile: outer.path) }
        return nil
    }

    private static func hasMacIcon(_ bundle: URL) -> Bool {
        guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")) else { return false }
        return info["CFBundleIconFile"] != nil || info["CFBundleIconName"] != nil
    }

    /// iOS (Simulator) bundles are flat: Info.plist and icon PNGs sit next to the executable.
    private static func iOSIcon(_ bundle: URL) -> NSImage? {
        guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) else { return nil }
        var names: [String] = []
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            if let icons = info[key] as? [String: Any],
               let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
               let files = primary["CFBundleIconFiles"] as? [String] {
                names += files
            }
        }
        if let files = info["CFBundleIconFiles"] as? [String] { names += files }
        let fileManager = FileManager.default
        for name in names.reversed() {
            for suffix in ["@3x.png", "@2x.png", ".png", "@2x~ipad.png", "~ipad.png"] {
                let file = bundle.appendingPathComponent(name + suffix)
                if fileManager.fileExists(atPath: file.path), let image = NSImage(contentsOf: file) {
                    return rounded(image)
                }
            }
        }
        return nil
    }

    /// iOS icon files are square; clip them like the Home Screen does.
    private static func rounded(_ image: NSImage) -> NSImage {
        let size = NSSize(width: 64, height: 64)
        return NSImage(size: size, flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).addClip()
            image.draw(in: rect)
            return true
        }
    }
}

extension Client {
    /// "Sprava (iPhone 17 Pro)" for simulator apps, the process name otherwise.
    var listName: String {
        if let device { return "\(name) (\(device))" }
        return name
    }
}

/// Sidebar/table label for a `displayName` key ("iPhone 17 Pro → Sprava" → "Sprava (iPhone 17 Pro)").
func clientListName(_ displayName: String?) -> String {
    // No owner found: almost always a macOS system service running as root, which Sniffer can't inspect.
    guard let displayName else { return "System process" }
    let parts = displayName.components(separatedBy: " → ")
    guard parts.count == 2 else { return displayName }
    return "\(parts[1]) (\(parts[0]))"
}
