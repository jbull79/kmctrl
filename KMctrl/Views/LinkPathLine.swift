import AppKit
import SwiftUI

/// What a session runs over: quiet on Ethernet, plain to see on Wi-Fi.
struct LinkPathLine: View {
    let path: LinkPath?
    let other: String
    var showsDetail = true

    var body: some View {
        if let path, let text = path.summary(other: other) {
            VStack(alignment: .leading, spacing: 2) {
                Label(text, systemImage: path.usesWiFi ? "wifi" : "cable.connector")
                    .font(path.usesWiFi ? .callout.weight(.medium) : .caption)
                    .foregroundStyle(path.usesWiFi ? Color.orange : Color.secondary)
                if path.usesWiFi, showsDetail {
                    Text(LinkPath.wifiDetail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(path.usesWiFi ? LinkPath.wifiDetail : text)
        }
    }
}

/// The menu-bar icon: a keyboard, with the Wi-Fi symbol beside it while a session runs over Wi-Fi.
enum MenuBarIcon {
    static func image(onWiFi: Bool) -> NSImage {
        let label = onWiFi ? "KMctrl, connected over Wi-Fi" : "KMctrl"
        let keyboard = symbol("keyboard", label)
        guard onWiFi else { return keyboard }
        // One drawn image: a menu-bar extra shows only the first of several.
        let wifi = symbol("wifi", label), gap: CGFloat = 3
        let size = NSSize(width: keyboard.size.width + gap + wifi.size.width, height: max(keyboard.size.height, wifi.size.height))
        let both = NSImage(size: size, flipped: false) { _ in
            keyboard.draw(at: NSPoint(x: 0, y: (size.height - keyboard.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
            wifi.draw(at: NSPoint(x: keyboard.size.width + gap, y: (size.height - wifi.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        both.isTemplate = true
        both.accessibilityDescription = label
        return both
    }

    private static func symbol(_ name: String, _ label: String) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)) ?? NSImage()
        image.isTemplate = true
        return image
    }
}
