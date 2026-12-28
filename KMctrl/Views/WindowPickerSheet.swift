import SwiftUI
import AppKit

/// Lists the windows another Mac offers; picking one opens it here.
struct WindowPickerSheet: View {
    @ObservedObject var service: WindowViewerService

    var body: some View {
        if let p = service.picking { content(p) } else { Color.clear.frame(width: 1, height: 1) }
    }

    private func open(_ w: SharedWindow) { service.open(w) }
    private func cancel() { service.cancelPicking() }

    private func content(_ picking: WindowViewerService.Picking) -> some View {
        VStack(alignment: .leading, spacing: Theme.s3) {
            Text("Windows on \(picking.peerName)").font(.headline)
            Group {
                if let error = picking.error {
                    Text(error).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if let windows = picking.windows {
                    if windows.isEmpty {
                        Text("\(picking.peerName) has no windows to share. Open the app you want on it, then try again.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(windows) { w in row(w) }
                            }
                        }
                        .frame(minHeight: 120, maxHeight: 360)
                    }
                } else {
                    HStack(spacing: Theme.s2) {
                        ProgressView().controlSize(.small)
                        Text("Asking \(picking.peerName)…").foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button(picking.error == nil ? "Cancel" : "Close") { cancel() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(Theme.s4)
        .frame(width: 420)
    }

    private func row(_ w: SharedWindow) -> some View {
        Button { open(w) } label: {
            HStack(spacing: Theme.s2) {
                Image(nsImage: Self.icon(for: w.bundleID)).resizable().frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 0) {
                    Text(w.title.isEmpty ? w.app : w.title).lineLimit(1)
                    Text(w.title.isEmpty ? "\(Int(w.width)) × \(Int(w.height))" : "\(w.app) · \(Int(w.width)) × \(Int(w.height))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }
            .contentShape(Rectangle())
            .padding(.vertical, 4).padding(.horizontal, 6)
        }
        .buttonStyle(.plain)
    }

    /// The app's icon if it is installed here too, else a generic window.
    static func icon(for bundleID: String?) -> NSImage {
        if let id = bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil) ?? NSImage()
    }
}
