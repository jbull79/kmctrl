import AppKit

/// The menu-bar icon: the app icon's two screens with the pointer crossing between them, as one
/// template glyph, and the Wi-Fi symbol beside it while a session runs over Wi-Fi.
enum MenuBarIcon {
    static func image(onWiFi: Bool) -> NSImage {
        let label = onWiFi ? "KMctrl, connected over Wi-Fi" : "KMctrl"
        let panes = mark(label)
        guard onWiFi else { return panes }
        // One drawn image: a menu-bar extra shows only the first of several.
        let wifi = NSImage(systemSymbolName: "wifi", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular)) ?? NSImage()
        let gap: CGFloat = 3
        let size = NSSize(width: panes.size.width + gap + wifi.size.width, height: max(panes.size.height, wifi.size.height))
        let both = NSImage(size: size, flipped: false) { _ in
            panes.draw(at: NSPoint(x: 0, y: (size.height - panes.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
            wifi.draw(at: NSPoint(x: panes.size.width + gap, y: (size.height - wifi.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        both.isTemplate = true
        both.accessibilityDescription = label
        return both
    }

    /// The glyph alone, 20 × 16 points: the back screen as an outline, the front one solid, and the
    /// pointer with a clear gap around it so it reads against both.
    static func mark(_ label: String = "KMctrl") -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 16), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(.black)
            ctx.setStrokeColor(.black)
            ctx.addPath(CGPath(roundedRect: CGRect(x: 1.2, y: 1.7, width: 11, height: 8.3), cornerWidth: 2, cornerHeight: 2, transform: nil))
            ctx.setLineWidth(1.4)
            ctx.strokePath()
            ctx.addPath(CGPath(roundedRect: CGRect(x: 7, y: 6.2, width: 12, height: 9), cornerWidth: 2.2, cornerHeight: 2.2, transform: nil))
            ctx.fillPath()
            let pointer = pointer(tip: CGPoint(x: 8.6, y: 3.0), height: 10.8)
            ctx.setBlendMode(.clear)
            ctx.addPath(pointer)
            ctx.setLineWidth(2.6)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.setBlendMode(.normal)
            ctx.addPath(pointer)
            ctx.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = label
        return image
    }

    /// The macOS pointer, tip at `tip`, pointing up and to the left, in a y-down space.
    private static func pointer(tip: CGPoint, height: CGFloat) -> CGPath {
        let u = height / 18.5
        let outline: [(CGFloat, CGFloat)] = [(0, 0), (0, 16), (4, 12.4), (6.9, 18.5), (9.3, 17.4), (6.5, 11.4), (11.6, 11.4)]
        let path = CGMutablePath()
        path.addLines(between: outline.map { CGPoint(x: tip.x + $0.0 * u, y: tip.y + $0.1 * u) })
        path.closeSubpath()
        return path
    }
}
