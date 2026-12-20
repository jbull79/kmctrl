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
