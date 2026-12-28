import SwiftUI

/// Single-screen KMctrl: control other Macs, and allow this Mac to be controlled.
struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var manager: ControlManager
    @EnvironmentObject private var discovery: DiscoveryService
    @EnvironmentObject private var hub: ControlHub
    @EnvironmentObject private var windowViewers: WindowViewerService
    @EnvironmentObject private var windowShare: WindowShareService
    @AppStorage(AppSettings.Keys.shareWindows) private var shareWindows = false
    @AppStorage(AppSettings.Keys.remoteWindows) private var remoteWindows = false
    // Mirror the accept-control switch through UserDefaults so every window (main, Settings,
    // menu bar) refreshes live — @Published alone doesn't redraw a non-key background window.
    @AppStorage(AppSettings.Keys.control) private var acceptControl = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: Theme.s4) {
                controlSection
                beControlledSection
            }
            .padding(Theme.s4)
        }
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle("KMctrl")
        .sheet(item: Binding(get: { windowViewers.picking },
                             set: { if $0 == nil { windowViewers.cancelPicking() } })) { _ in
            WindowPickerSheet(service: windowViewers)
        }
        .alert("Allow keyboard & mouse control?", isPresented: Binding(
            get: { manager.pendingControlRequest != nil },
            set: { if !$0 { manager.resolveControlPending(false) } })
        ) {
            Button("Decline", role: .cancel) { manager.resolveControlPending(false) }
            Button("Allow") { manager.resolveControlPending(true) }
        } message: {
            if let r = manager.pendingControlRequest {
                Text("A Mac calling itself “\(r.peerName)” wants to control this Mac's keyboard and mouse.\n\nFingerprint: \(r.fingerprint)\n\nAny Mac can choose that name — only Allow if the fingerprint matches the one shown in KMctrl on your other Mac. Allowing trusts it for future control.")
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Theme.s2) {
            Image(nsImage: MenuBarIcon.mark()).renderingMode(.template).foregroundStyle(.tint)
            Text(settings.deviceName).fontWeight(.semibold)
            Spacer()
            if let by = manager.controlActiveFrom {
                Label("Controlled by \(by)", systemImage: "dot.radiowaves.left.and.right")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
    }

    // MARK: Control another Mac

    private var controlSection: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            SectionLabel("Control a device")

            ForEach(hub.active) { host in
                HostCard(host: host, name: hub.name(of: host), regrabEnabled: settings.regrabHotkeyEnabled)
            }

            if discovery.peers.isEmpty {
                HStack(spacing: Theme.s2) {
                    ProgressView().controlSize(.small)
                    Text("Looking for nearby Macs running KMctrl…").foregroundStyle(.secondary)
                }
                .padding(.vertical, Theme.s2)
            } else {
                ForEach(discovery.peers) { peer in peerRow(peer) }
            }
        }
    }

    private func peerRow(_ peer: Peer) -> some View {
        HStack(spacing: Theme.s3) {
            Image(systemName: "desktopcomputer").font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(peer.name).fontWeight(.medium)
                if let a = peer.address {
                    Text(a).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if remoteWindows {
                Button("Windows…") { windowViewers.choose(from: peer, localName: settings.deviceName) }
                    .help("Show a window from \(peer.name) here, and use it with this Mac's keyboard and mouse")
            }
            Button("Control") { hub.connect(to: peer, localName: settings.deviceName) }
                .disabled((hub.host(named: peer.name)?.state ?? .idle) != .idle)
        }
        .padding(Theme.s3)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.cardFill))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    // MARK: Be controlled

    private var beControlledSection: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            SectionLabel("Allow this Mac to be controlled")
            if let by = manager.controlActiveFrom {
                HStack(spacing: Theme.s2) {
                    StatusDot(color: .orange)
                    Text("Being controlled by \(by)").fontWeight(.medium)
                    Spacer()
                    Button("Disconnect") { manager.disconnectControlled() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                LinkPathLine(path: manager.controlledPath, other: by)
                    .padding(.bottom, Theme.s1)
            }
            Toggle("Accept keyboard & mouse control from trusted Macs", isOn: $acceptControl)
                .toggleStyle(.switch)
                .onChange(of: acceptControl) { on in
                    settings.controlEnabled = on                // keep the model + services in sync
                    if !on { manager.disconnectControlled() }   // ending acceptance ends any session
                }
            Text("Window mode needs no permissions. Edge mode (bump a screen edge) needs Accessibility + Input Monitoring — grant them in Settings → Control.")
                .font(.caption).foregroundStyle(.secondary)
            if remoteWindows {
                Divider().padding(.vertical, Theme.s1)
                ForEach(windowShare.sharing, id: \.self) { line in
                    HStack(spacing: Theme.s2) {
                        StatusDot(color: .orange)
                        Text("Sharing \(line)").fontWeight(.medium).lineLimit(2)
                        Spacer()
                    }
                }
                if !windowShare.sharing.isEmpty {
                    Button("Stop sharing windows") { windowShare.stopAll() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                Toggle("Share windows with trusted Macs", isOn: $shareWindows)
                    .toggleStyle(.switch)
                    .onChange(of: shareWindows) { on in
                        settings.shareWindows = on
                        if on, !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
                        if !on { windowShare.stopAll() }
                    }
                if shareWindows, let why = WindowShareService.blocker(thisMac: settings.deviceName) {
                    Text(why).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("A trusted Mac can show one of this Mac's windows and use it. Its clicks and typing reach only that window's app. Needs Screen Recording and Accessibility here.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Theme.s3)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.cardFill))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

/// One open session: its state, and the buttons for it.
private struct HostCard: View {
    @ObservedObject var host: ControlHost
    let name: String
    let regrabEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            HStack(spacing: Theme.s2) {
                StatusDot(color: host.state == .capturing ? .green : .orange)
                Text(statusText).fontWeight(.medium)
                Spacer()
                if host.state != .connecting {
                    Button("Wake screen") { host.wakeRemoteDisplay() }
                        .help("Wake \(name)'s display")
                }
                Button("Disconnect") { host.disconnect() }
            }
            LinkPathLine(path: host.path, other: name)
            if let err = host.lastError { Text(err).font(.caption).foregroundStyle(.red) }
            if host.state == .connected {
                Button { host.beginCapture() } label: {
                    Label("Start controlling", systemImage: "cursorarrow.rays").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Text("Your keyboard & mouse drive \(name). Press ⌃⌥⌘ to release\(regrabEnabled ? " · \(HotkeyMonitor.label) re-grabs" : "").")
                    .font(.caption).foregroundStyle(.secondary)
            } else if host.state == .capturing {
                Text("Controlling \(name) — press ⌃⌥⌘ to release.")
                    .font(.caption).foregroundStyle(.green)
            }
        }
        .padding(Theme.s3)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.cardFill))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1))
    }

    private var statusText: String {
        switch host.state {
        case .idle: return ""
        case .connecting:
            return host.reconnecting ? "Connection lost — reconnecting to \(name)…" : "Connecting to \(name)…"
        case .connected: return "Connected to \(name)"
        case .capturing: return "Controlling \(name)"
        }
    }
}
