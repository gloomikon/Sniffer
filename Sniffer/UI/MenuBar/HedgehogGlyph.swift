import AppKit

/// Sniffer's menu-bar glyph: a hedgehog in profile facing right, drawn as vectors into a template image
/// so it is crisp at every scale and tinted by the menu bar. `filled` marks the system proxy as on.
nonisolated enum HedgehogGlyph {
    /// Points. The menu bar is 24 pt tall; 18 pt matches SF Symbols at the default size.
    static let size = NSSize(width: 24, height: 18)

    static func image(filled: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            draw(filled: filled)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = filled ? "Sniffer, macOS proxy overridden" : "Sniffer"
        return image
    }

    /// Draws in a 24 × 18 pt flipped space (y grows downwards).
    static func draw(filled: Bool) {
        NSColor.black.set()
        let line: CGFloat = 1.5

        // Body: half of an ellipse for the back, then the head tapering into a snout.
        let body = NSBezierPath()
        let center = NSPoint(x: 10, y: 14)
        let rx: CGFloat = 8, ry: CGFloat = 9
        func onBack(_ degrees: CGFloat) -> NSPoint {
            let t = degrees * .pi / 180
            return NSPoint(x: center.x + rx * cos(t), y: center.y - ry * sin(t))
        }
        body.move(to: onBack(180))
        for degrees in stride(from: CGFloat(176), through: 40, by: -4) {
            body.line(to: onBack(degrees))
        }
        // Forehead → snout tip → chin.
        body.curve(to: NSPoint(x: 21.2, y: 11.3),
                   controlPoint1: NSPoint(x: 17.6, y: 8.0),
                   controlPoint2: NSPoint(x: 19.8, y: 9.9))
        body.curve(to: NSPoint(x: 16.5, y: 14),
                   controlPoint1: NSPoint(x: 20.6, y: 13.2),
                   controlPoint2: NSPoint(x: 18.4, y: 14))
        body.close()
        body.lineWidth = line
        body.lineJoinStyle = .round
        body.lineCapStyle = .round

        // Spines: short strokes on the back, leaning towards the tail.
        let spines = NSBezierPath()
        for degrees: CGFloat in [158, 132, 106, 80, 56] {
            let base = onBack(degrees)
            let t = (degrees + 28) * .pi / 180
            spines.move(to: base)
            spines.line(to: NSPoint(x: base.x + 3.4 * cos(t), y: base.y - 3.4 * sin(t)))
        }
        spines.lineWidth = line
        spines.lineCapStyle = .round

        // Legs.
        let legs = NSBezierPath()
        for x: CGFloat in [6, 14] {
            legs.move(to: NSPoint(x: x, y: 14))
            legs.line(to: NSPoint(x: x, y: 16.2))
        }
        legs.lineWidth = line
        legs.lineCapStyle = .round

        // Closed eye: a small downward arc.
        let eye = NSBezierPath()
        eye.move(to: NSPoint(x: 14.7, y: 10.5))
        eye.curve(to: NSPoint(x: 17.1, y: 10.8),
                  controlPoint1: NSPoint(x: 15.3, y: 11.7),
                  controlPoint2: NSPoint(x: 16.5, y: 11.8))
        eye.lineWidth = 1.2
        eye.lineCapStyle = .round

        let nose = NSBezierPath(ovalIn: NSRect(x: 21.0, y: 10.0, width: 2.6, height: 2.6))

        if filled {
            body.fill()
            body.stroke()
            spines.stroke()
            legs.stroke()
            nose.fill()
            // The eye is cut out of the filled head.
            NSGraphicsContext.current?.compositingOperation = .clear
            eye.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
        } else {
            body.stroke()
            spines.stroke()
            legs.stroke()
            eye.stroke()
            nose.fill()
        }
    }

    /// Renders the glyph to PNG at `scale` (for previews and docs).
    static func pngData(filled: Bool, scale: CGFloat) -> Data? {
        let pixels = NSSize(width: size.width * scale, height: size.height * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image(filled: filled).draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}
