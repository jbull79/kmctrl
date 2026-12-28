import SwiftUI
import AppKit

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var manager: ControlManager
    @EnvironmentObject private var updates: UpdateChecker

    private enum Presence: String, CaseIterable, Identifiable {
        case both = "Dock + Menu bar", dock = "Dock only", menuBar = "Menu bar only"
        var id: String { rawValue }
    }
    private var presence: Presence {
        if settings.hideDockIcon { return .menuBar }
        return settings.menuBarVisible ? .both : .dock
    }
    private func setPresence(_ p: Presence) {
        switch p {
        case .both:    settings.menuBarVisible = true;  model.setHideDockIcon(false)
        case .dock:    settings.menuBarVisible = false; model.setHideDockIcon(false)
        case .menuBar: settings.menuBarVisible = true;  model.setHideDockIcon(true)
        }
    }

    @State private var portText = ""
    @State private var localIP: String?
    // Live cross-window mirror of the accept-control switch (see ContentView).
    @AppStorage(AppSettings.Keys.control) private var acceptControl = false
    @AppStorage(AppSettings.Keys.keepAwake) private var keepAwake = false
    @AppStorage(AppSettings.Keys.remoteWindows) private var remoteWindows = false

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gear") }
            control.tabItem { Label("Control", systemImage: "keyboard") }
            LogsView().tabItem { Label("Diagnostics", systemImage: "doc.text.magnifyingglass") }
        }
        .frame(width: 460, height: 440)
        .onAppear {
            portText = String(settings.port)
            localIP = LocalNetwork.ipv4Address()
            manager.readiness.refresh()
        }
    }

    private var general: some View {
        Form {
            Section("This device") {
                TextField("Name", text: $settings.deviceName)
                HStack {
                    TextField("Port", text: $portText).frame(width: 90)
                    Button("Apply") {
                        if let p = UInt16(portText) { settings.port = p }
                        manager.restartServices()
                    }
                }
                if let ip = localIP {
                    Labeled("Address") {
                        Text(verbatim: "\(ip):\(settings.port)")
                            .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            Section {
                Picker("Show KMctrl in", selection: Binding(
                    get: { presence }, set: { setPresence($0) })) {
                    ForEach(Presence.allCases) { Text($0.rawValue).tag($0) }
                }
            } header: {
                Text("Appearance")
            } footer: {
                Text("Run from the Dock, the menu bar, or both.")
            }
            Section {
                HStack {
                    Text("KMctrl \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                    Spacer()
                    if let a = updates.available {
                        Button("Download \(a.version)") { NSWorkspace.shared.open(a.url) }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    } else if updates.checking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(updates.lastError != nil ? "Unavailable"
                             : updates.lastChecked == nil ? "Not checked yet" : "Up to date")
                            .foregroundStyle(.secondary)
                    }
                    Button("Check now") { Task { await updates.checkNow() } }.disabled(updates.checking)
                }
                Toggle("Check for updates on GitHub daily", isOn: $settings.updateCheckEnabled)
                if let e = updates.lastError { Text(e).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("Updates")
            } footer: {
                Text("Checks github.com/jbull79/kmctrl/releases. Downloads open in your browser; the app does not update itself.")
            }
            Section {
                Toggle("Keep this Mac awake (no sleep, no Away)", isOn: $keepAwake)
                    .onChange(of: keepAwake) { on in
                        settings.keepAwakeEnabled = on
                        model.keepAwake.setEnabled(on)
                        manager.readiness.refresh()
                        if on && !manager.readiness.accessibility {
                            manager.readiness.requestAccessibility()   // prompt + open the pane
                        }
                    }
                if keepAwake {
                    if manager.readiness.accessibility {
                        Label("On — this Mac won't idle-sleep and stays Available.", systemImage: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(.green)
                    } else {
                        HStack(spacing: Theme.s2) {
                            Label("Keeping this Mac awake. Preventing Away needs Accessibility (may be blocked by MDM).",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                            Spacer()
                            Button("Grant…") { manager.readiness.requestAccessibility() }
                                .controlSize(.small)
                        }
                    }
                }
            } header: {
                Text("Presence")
            } footer: {
                Text("Posts a harmless F15 keystroke every few minutes so this Mac stays marked active in Teams/Slack. Local only; nothing is sent to another Mac. Needs Accessibility — a managed (MDM) Mac may block it.")
            }
            Section {
                Toggle("Remote windows", isOn: $remoteWindows)
                    .onChange(of: remoteWindows) { on in settings.remoteWindowsEnabled = on }
            } header: {
                Text("Experimental")
            } footer: {
                Text("Show a window from another Mac here and use it, or share this Mac's windows with Macs you trust. Off: the Windows button and sharing are hidden, other Macs can't ask for windows, and everything else works as before. Turn it on on both Macs.")
            }
        }
        .groupedForm()
    }

    /// Every Mac's place. Until a Mac has connected under 1.1 there are none by name, so the
    /// one placed before (saved without a name) is edited as "".
    private var placements: Binding<[String: PeerPlacement]> {
        Binding(get: {
            guard settings.placements.isEmpty else { return settings.placements }
            return ["": PeerPlacement(edge: settings.controlEdge, displayID: settings.handoffDisplayID,
                                      identity: settings.handoffDisplayIdentity, offsetMM: settings.handoffOffsetMM,
                                      remoteScreen: settings.remoteScreen)]
        }, set: { new in
            if settings.placements.isEmpty, new.count == 1, let p = new[""] {
                settings.controlEdge = p.edge
                settings.handoffDisplayID = p.displayID
                settings.handoffDisplayIdentity = p.identity
                settings.handoffOffsetMM = p.offsetMM
            } else {
                settings.placements = new.filter { !$0.key.isEmpty }
            }
        })
    }

    private var control: some View {
        Form {
            Section {
                Toggle("Accept control from trusted Macs", isOn: $acceptControl)
                    .onChange(of: acceptControl) { on in
                        settings.controlEnabled = on
                        if !on { manager.disconnectControlled() }
                    }
                Toggle("Show the floating \"Controlled by\" badge", isOn: $settings.showControlledBadge)
            } header: {
                Text("This Mac")
            } footer: {
                Text("When on, another trusted Mac can control this one (you confirm the first time). The badge sits bottom-right; the menu bar always shows who is controlling with a Disconnect button.")
            }

            if let arrangement = settings.controllerArrangement {
                Section {
                    ControllerArrangementView(arrangement: arrangement)
                } header: {
                    Text("Arrangement on \(settings.controllerArrangementFrom ?? "the controlling Mac")")
                } footer: {
                    Text("Where this Mac sits among the controlling Mac's screens, as it last sent it. The highlighted edges lead here. Change it in KMctrl's Settings on that Mac.")
                }
            }

            TrustedMacsSection(trust: manager.trust)

            Section {
                Toggle("Use edge mode to drive another Mac", isOn: $settings.useEdgeMode)
                ScreenArrangementView(placements: placements)
            } header: {
                Text("Edge hand-off arrangement")
            } footer: {
                Text("Drag each Mac next to the monitor it physically sits beside — or onto the seam between two monitors it sits between — then slide it along that edge to where it really is. Macs are drawn to physical size; click one to see its edges. Every monitor edge next to it hands off, and the pointer crosses at the matching place. Put two Macs side by side and the pointer goes straight from one to the other; one can't cover another. A Mac you control for the first time gets a free spot. Edge mode needs Accessibility + Input Monitoring (below); window mode (click-to-capture) needs neither.")
            }

            Section {
                HStack(spacing: 8) {
                    pip(manager.readiness.allReady)
                    Text(manager.readiness.allReady ? "Ready for edge mode" : "Window mode only (no permissions)")
                        .fontWeight(.medium)
                    Spacer()
                    Button("Re-check") { manager.readiness.refresh() }
                }
                readinessRow("Accessibility", ok: manager.readiness.accessibility,
                             hint: "Inject + consume input") { manager.readiness.requestAccessibility() }
                readinessRow("Input Monitoring", ok: manager.readiness.inputMonitoring,
                             hint: "Capture keyboard & mouse") { manager.readiness.requestInputMonitoring() }
                HStack(spacing: 10) {
                    pip(manager.readiness.eventTapCreatable)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Live event tap")
                        Text("Run manually — can crash a locked-down (MDM) Mac.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Test") { manager.readiness.probeEventTap() }
                }
            } header: {
                Text("Edge-mode permissions")
            } footer: {
                Text("Window mode (click-to-capture) needs none of these and works on a locked-down MDM Mac. Edge mode needs Accessibility + Input Monitoring.")
            }

            Section {
                Toggle("Clipboard follows control", isOn: $settings.clipboardSyncEnabled)
            } header: {
                Text("Clipboard")
            } footer: {
                Text("When you start controlling, this Mac's clipboard (text or image) is handed to the other Mac; when you release control, the other Mac's clipboard comes back. Nothing is polled in between. Trusted Macs only; both Macs must have this on.")
            }

            Section {
                Toggle("Press \(HotkeyMonitor.label) to start controlling again", isOn: $settings.regrabHotkeyEnabled)
            } header: {
                Text("Re-grab hotkey")
            } footer: {
                Text("Works while a session is connected, from any app. While controlling, \(HotkeyMonitor.label) also releases — even if a system dialog has taken the keyboard. ⌃⌥⌘ alone still releases. No permissions needed.")
            }

            Section {
                HStack {
                    Slider(value: $settings.mouseSensitivity, in: AppSettings.mouseSensitivityRange, step: 0.25)
                    Text(String(format: "%.2g×", settings.mouseSensitivity))
                        .monospacedDigit().frame(width: 44, alignment: .trailing)
                    Button("Reset") { settings.mouseSensitivity = 1.0 }
                        .disabled(settings.mouseSensitivity == 1.0)
                }
            } header: {
                Text("Mouse speed")
            } footer: {
                Text("Scales how far the remote pointer moves for each movement of your mouse. Takes effect immediately.")
            }

            Section {
                Toggle("Switch to the other Mac at the screen edge", isOn: $settings.pointerEdgeSwitch)
                Toggle("Return control at the other Mac's edge", isOn: $settings.returnAtEdge)
            } header: {
                Text("Edge switching without permissions")
            } footer: {
                Text("Uses the edge from the arrangement above. Rest the pointer on that edge for a moment to take control; on the other Mac, push past the opposite edge to come back (never while a button is held). Needs no Accessibility or Input Monitoring on this Mac. Takes effect on the next connection. If macOS won't give KMctrl focus, the switch is skipped and noted in Diagnostics.")
            }
        }
        .groupedForm()
        .onAppear { manager.readiness.refresh() }
    }

    @ViewBuilder
    private func readinessRow(_ title: String, ok: Bool, hint: String, grant: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            pip(ok)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok { Button("Grant…", action: grant) }
        }
    }

    private func pip(_ ok: Bool) -> some View {
        StatusDot(color: ok ? .green : .red, size: 11)
    }
}
