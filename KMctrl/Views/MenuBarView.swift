import SwiftUI
import AppKit

/// Menu-bar popover for quick control. KMctrl can run from the menu bar, the Dock, or both.
struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var manager: ControlManager
    @EnvironmentObject private var discovery: DiscoveryService
    @EnvironmentObject private var hub: ControlHub
    @EnvironmentObject private var updates: UpdateChecker
    // Live cross-window mirror of the accept-control switch (see ContentView).
    @AppStorage(AppSettings.Keys.control) private var acceptControl = false
    @AppStorage(AppSettings.Keys.keepAwake) private var keepAwake = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            HStack(spacing: Theme.s2) {
                Image(nsImage: MenuBarIcon.mark()).renderingMode(.template).foregroundStyle(.tint)
                Text(settings.deviceName).fontWeight(.semibold).lineLimit(1)
                Spacer()
            }
            if let by = manager.controlActiveFrom {
                HStack {
                    Label("Controlled by \(by)", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Disconnect") { manager.disconnectControlled() }
                        .controlSize(.small)
                }
                LinkPathLine(path: manager.controlledPath, other: by, showsDetail: false)
            } else {
                Text("\(discovery.peers.count) nearby device\(discovery.peers.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(hub.active.filter { $0.state != .connecting }) { host in
                HostPathLine(host: host, name: hub.name(of: host))
                Button("Wake \(hub.name(of: host))'s screen") { host.wakeRemoteDisplay() }
            }

            Divider()

            Toggle("Accept control", isOn: $acceptControl)
                .toggleStyle(.switch).controlSize(.mini)
                .onChange(of: acceptControl) { on in
                    settings.controlEnabled = on
                    if !on { manager.disconnectControlled() }
                }
            Toggle("Keep awake (no sleep, no Away)", isOn: $keepAwake)
                .toggleStyle(.switch).controlSize(.mini)
                .onChange(of: keepAwake) { on in
                    settings.keepAwakeEnabled = on
                    model.keepAwake.setEnabled(on)
                    if on {
                        manager.readiness.refresh()
                        if !manager.readiness.accessibility { manager.readiness.requestAccessibility() }
                    }
                }
            Toggle("Clipboard follows control", isOn: $settings.clipboardSyncEnabled)
                .toggleStyle(.switch).controlSize(.mini)
            Toggle("Show Dock icon", isOn: Binding(
                get: { !settings.hideDockIcon }, set: { model.setHideDockIcon(!$0) }))
                .toggleStyle(.switch).controlSize(.mini)

            Divider()

            if let a = updates.available {
                Button("Update to \(a.version)…") { NSWorkspace.shared.open(a.url) }
            }
            OpenMainWindowButton(model: model)
            if #available(macOS 14, *) {
                SettingsLink { Text("Settings…") }
            } else {
                Button("Settings…") {
                    NSApp.activate(ignoringOtherApps: true)
                    // The Settings scene's action was renamed in 13.
                    if #available(macOS 13, *) {
                        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                    } else {
                        NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
                    }
                }
            }
            Button("Quit KMctrl") { NSApplication.shared.terminate(nil) }
        }
        .padding(Theme.s3)
        .frame(width: 240)
    }
}

/// Watches the session itself, so the line changes the moment its path does.
private struct HostPathLine: View {
    @ObservedObject var host: ControlHost
    let name: String
    var body: some View { LinkPathLine(path: host.path, other: name, showsDetail: false) }
}

/// Brings back the one main window; opening another each time piled them up.
private struct OpenMainWindowButton: View {
    let model: AppModel
    var body: some View {
        if #available(macOS 13, *) {
            WithOpenWindow(model: model)
        } else {
            // macOS 12 has no openWindow: AppKit's New Window makes one from the WindowGroup.
            Button("Open KMctrl") {
                if let w = model.mainWindow { w.makeKeyAndOrderFront(nil) } else {
                    NSApp.sendAction(#selector(NSResponder.newWindowForTab(_:)), to: nil, from: nil)
                }
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    @available(macOS 13, *)
    private struct WithOpenWindow: View {
        let model: AppModel
        @Environment(\.openWindow) private var openWindow
        var body: some View {
            Button("Open KMctrl") {
                if let w = model.mainWindow { w.makeKeyAndOrderFront(nil) } else { openWindow(id: "main") }
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}
