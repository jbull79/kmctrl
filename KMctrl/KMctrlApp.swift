import SwiftUI
import AppKit
import Combine

/// Top-level app state.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let settings = AppSettings()
    let manager: ControlManager      // controlled side (listen + inject)
    let hub = ControlHub()           // controlling side: one session per Mac driven (capture + send)
    let keepAwake = KeepAwake()      // local presence keep-alive
    let hotkey: HotkeyMonitor        // ⌃⌥⌘K re-grab
    let updates = UpdateChecker()    // daily GitHub release check
    let windowViewers = WindowViewerService()   // windows shown here from other Macs
    /// The main window, captured when ContentView first appears. SwiftUI keeps it alive
    /// when closed, so the re-grab hotkey can bring it back from menu-bar-only use.
    weak var mainWindow: NSWindow?
    /// A session, either way round, has an end on Wi-Fi: the icons say so.
    @Published private(set) var onWiFi = false
    private var bag = Set<AnyCancellable>()

    private init() {
        let manager = ControlManager(settings: settings)
        let hub = hub
        self.manager = manager
        hotkey = HotkeyMonitor { hub.regrab() }
        hub.mainWindowProvider = { [weak self] in self?.mainWindow }
        let settings = settings
        updates.isEnabled = { settings.updateCheckEnabled }
        settings.$mouseSensitivity.sink { v in hub.mouseSensitivity = v }.store(in: &bag)
        // Each session starts from the switches and that Mac's own place in the arrangement.
        hub.configure = { host, name in
            host.edgeModeEnabled = settings.useEdgeMode          // window mode unless edge mode is on
            host.pointerEdgeSwitch = settings.pointerEdgeSwitch  // switch at the edge without permissions
            host.returnAtEdge = settings.returnAtEdge            // push back across to return
            let p = settings.ensurePlacement(for: name, monitors: HandoffMonitor.current())
            host.controlEdge = p.edge
            host.controlDisplayID = p.displayID
            host.controlDisplayIdentity = p.identity
            host.handoffOffsetMM = p.offsetMM
            host.remoteScreenFallback = p.remoteScreen
            host.onRemoteScreen = { settings.remoteScreenChanged($0, for: name) }   // its size, for the arrangement
        }
        // Arrangement edits in Settings apply to open sessions straight away. A drag commits
        // edge, monitor and position together, so let the burst settle first.
        settings.$placements
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { hub.placementsChanged($0) }
            .store(in: &bag)
        LogExchange.shared.deviceName = { settings.deviceName }
        // Remote windows sits behind its own switch; turning it off ends whatever it has open.
        let viewers = windowViewers, share = manager.windowShare
        viewers.isEnabled = { settings.remoteWindowsEnabled }
        settings.$remoteWindowsEnabled
            .removeDuplicates()
            .sink { on in
                guard !on else { return }
                viewers.closeAll()
                share.stopAll()
            }
            .store(in: &bag)
        // Marks each launch in the log on disk, which runs on across restarts.
        let info = Bundle.main.infoDictionary
        DebugLog.log("app: KMctrl \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")) started, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // Hotkey is live only while there is a session to re-enter.
        settings.$regrabHotkeyEnabled.combineLatest(hub.$anyActive)
            .map { on, active in on && active }
            .removeDuplicates()
            .sink { [hotkey] on in hotkey.setEnabled(on) }
            .store(in: &bag)
        hub.$usesWiFi.combineLatest(manager.$controlledPath)
            .map { driving, driven in driving || driven?.usesWiFi == true }
            .removeDuplicates().dropFirst()
            .sink { [weak self] on in
                self?.onWiFi = on
                NSApplication.shared.dockTile.badgeLabel = on ? "Wi-Fi" : nil
            }
            .store(in: &bag)
        // Clipboard sync follows the controlling session's lifetime.
        // Clipboard travels over whichever control link this Mac is on: as the controlled
        // Mac, a ControlReturn back to the controller; as the controller, a .clipboard event.
        manager.clipboard.transport = { payload, fp in
            if let link = manager.controlledLink {
                // Off the main thread: a large image on a stalled link must not freeze the app.
                let sent = await Task.detached { link.sendSecureObjectSync(ControlReturn(clipboard: payload)) }.value
                guard sent else { throw LinkError.closed }
            } else {
                try hub.sendClipboard(payload, to: fp)
            }
        }
        hub.onClipboardReceived = { payload, fp in
            manager.clipboard.receive(payload, from: fp)
            // Handed back by a Mac just left for another: it follows the keyboard on.
            if let c = hub.capturing, let next = c.peerFingerprint, next != fp {
                manager.clipboard.pushNow(reason: "followed the keyboard to \(hub.name(of: c))")
            }
        }
        hub.hostCheck = { name, fp in manager.trust.checkHost(name: name, fingerprint: fp) }
        hub.onStateChange = { _, old, new, fp in
            guard let fp else { return }
            switch ClipboardSessionPolicy.action(from: old, to: new) {
            case .activate:
                if hub.capturing == nil { manager.clipboard.setActive(true, sessionFingerprint: fp) }
            case .push:
                manager.clipboard.setActive(true, sessionFingerprint: fp)
                manager.clipboard.pushNow(reason: "control started")   // clipboard follows the keyboard
            case .deactivate:
                manager.clipboard.deactivate(ifSession: fp)
            case .none: break
            }
        }
    }

    private var started = false

    /// Once per launch. It runs from the main window's onAppear, which fires again for every
    /// window opened later — each extra run leaked an update timer and rebound the listener.
    func start() {
        // SO_NOSIGPIPE can't be set on a socket that was reset the moment it connected, so this
        // is what stops a send on one from killing the app without a crash report.
        signal(SIGPIPE, SIG_IGN)
        guard !started, !TestRun.isActive else { return }
        started = true
        _ = HealthMonitor.appStarted
        // Load the identity key now, off the main thread. A Keychain read blocks its caller
        // until any password prompt is answered; doing it lazily on the main thread during a
        // session froze the app with the pointer hidden (0.8.0–0.8.6). After this it is cached.
        Task.detached(priority: .userInitiated) { _ = CryptoService.identitySigningKey() }
        LocalNetwork.startTrackingInterfaceOrder()   // follow macOS's interface ranking from launch
        SystemEventLog.shared.start()   // sleep, wake and network changes, for Diagnostics
        manager.startServices()
        urlCommands.install { [weak self] in self?.pullLogs() }
        applyActivationPolicy()
        if settings.keepAwakeEnabled { keepAwake.start() }
        updates.start()
        if #unavailable(macOS 13) { statusItem.install(model: self) }   // MenuBarExtra does it on 13+
    }

    /// macOS 12's menu-bar item (MenuBarExtra needs 13).
    private let statusItem = StatusItemController()

    private let urlCommands = URLCommands()

    /// Save this Mac's diagnostics log and ask the other Mac in each open session for its log
    /// (Settings → Diagnostics, or `open -g kmctrl://logs`). All of it lands in ~/Library/Logs/KMctrl.
    func pullLogs() {
        let logs = LogExchange.shared
        logs.saveOwn()
        var asked = false
        for name in hub.requestPeerLogs() { logs.asked(name); asked = true }
        if manager.requestPeerLog() { logs.asked(manager.controlActiveFrom ?? "the other Mac"); asked = true }
        if !asked { logs.noPeer() }
    }

    /// Dock icon visibility. The menu-bar item is controlled separately (settings.menuBarVisible).
    func applyActivationPolicy() {
        NSApp.setActivationPolicy(settings.hideDockIcon ? .accessory : .regular)
    }

    func setHideDockIcon(_ hide: Bool) {
        settings.hideDockIcon = hide
        applyActivationPolicy()
        if !hide { NSApp.activate(ignoringOtherApps: true) }
    }
}

/// Picks the app for this macOS: MenuBarExtra and content-sized windows need 13, and a scene
/// can't be switched on the OS version inside one `App`.
@main
enum KMctrlLauncher {
    static func main() {
        if #available(macOS 13, *) { KMctrlApp.main() } else { KMctrlAppMonterey.main() }
    }
}

extension View {
    /// Everything KMctrl's views read from the environment.
    func kmctrlEnvironment(_ model: AppModel) -> some View {
        environmentObject(model)
            .environmentObject(model.settings)
            .environmentObject(model.manager)
            .environmentObject(model.manager.discovery)
            .environmentObject(model.hub)
            .environmentObject(model.updates)
            .environmentObject(model.windowViewers)
            .environmentObject(model.manager.windowShare)
    }
}

/// The main window's content, the same on every macOS.
struct MainWindowContent: View {
    @ObservedObject var model: AppModel
    var body: some View {
        ContentView()
            .kmctrlEnvironment(model)
            .frame(width: 440)
            .onAppear { model.start() }
            .background(WindowAccessor { model.mainWindow = $0 })
    }
}

@available(macOS 13, *)
struct KMctrlApp: App {
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup(id: "main") { MainWindowContent(model: model) }
            .windowResizability(.contentSize)
            .windowToolbarStyle(.unified)

        MenuBarExtra(isInserted: Binding(
            get: { model.settings.menuBarVisible },
            set: { model.settings.menuBarVisible = $0 })
        ) {
            MenuBarView().kmctrlEnvironment(model)
        } label: {
            Image(nsImage: MenuBarIcon.image(onWiFi: model.onWiFi))
        }
        .menuBarExtraStyle(.window)

        Settings { SettingsView().kmctrlEnvironment(model) }
    }
}

/// macOS 12: the same windows, with the menu-bar item made by `StatusItemController`.
struct KMctrlAppMonterey: App {
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup { MainWindowContent(model: model) }
            .windowToolbarStyle(.unified)

        Settings { SettingsView().kmctrlEnvironment(model) }
    }
}
