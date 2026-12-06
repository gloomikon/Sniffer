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

    static func icon(for client: Client?) -> NSImage {
        guard let client else { return unknown }
        let path = client.executablePath
        if let cached = cache[path] { return cached }
        let image = load(path) ?? generic
        image.size = NSSize(width: 16, height: 16)
        cache[path] = image
        return image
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
    guard let displayName else { return "Unknown" }
    let parts = displayName.components(separatedBy: " → ")
    guard parts.count == 2 else { return displayName }
    return "\(parts[1]) (\(parts[0]))"
}
