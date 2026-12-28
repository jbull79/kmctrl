import Foundation
import Network
import IOKit.pwr_mgt

/// Owns the *controlled* side: listens for inbound connections, runs the authenticated
/// handshake, and routes `.control` sessions to a `ControlInjector` (and `.status` queries to
/// a readiness report). Also owns Bonjour discovery + listener rebind on network change.
/// The *controlling* side is `ControlHost`.
/// A first-time request from an untrusted peer to control this Mac. Accepting trusts it so
/// future control sessions are silent.
@MainActor
final class ControlApprovalRequest: ObservableObject, Identifiable {
    let id = UUID()
    let peerName: String
    let fingerprint: String
    private var respond: ((Bool) -> Void)?
    init(peerName: String, fingerprint: String, respond: @escaping (Bool) -> Void) {
        self.peerName = peerName; self.fingerprint = fingerprint; self.respond = respond
    }
    /// Answers once; a later answer (the timeout after a click, or the reverse) is ignored.
    func resolve(_ accepted: Bool) {
        let r = respond
        respond = nil
        r?(accepted)
    }
}

/// Controllers whose session was ended from this Mac. The kill switch has to stay a kill switch:
/// their automatic reconnects are refused until someone connects from that Mac on purpose.
struct ControllerKickList {
    private var kicked: Set<String> = []

    mutating func kick(_ fingerprint: String) { kicked.insert(fingerprint) }

    mutating func allows(_ fingerprint: String, isReconnect: Bool) -> Bool {
        if isReconnect { return !kicked.contains(fingerprint) }
        kicked.remove(fingerprint)
        return true
    }
}

@MainActor
final class ControlManager: ObservableObject {
    /// A controller that has come back has given up on its old session, even if this Mac hasn't
    /// noticed yet. Another Mac's session is not its to end.
    nonisolated static func replacesSession(of current: String?, with new: String) -> Bool { current == new }

    let settings: AppSettings
    let receiver = ReceiverServer()
    let discovery = DiscoveryService()
    let windowShare: WindowShareService
    let trust = TrustStore()
    let readiness = ControlReadiness()
    let clipboard: ClipboardSync

    /// Peer currently controlling this Mac, if any.
    @Published var controlActiveFrom: String?
    /// What that session runs over, for the icon and window.
    @Published private(set) var controlledPath: LinkPath?
    /// A first-time request from an untrusted peer to control this Mac.
    @Published var pendingControlRequest: ControlApprovalRequest?
    /// An unanswered Allow prompt is declined after this long, freeing the connection.
    static let approvalTimeout: TimeInterval = 60
    /// A connection that has finished the handshake must say what it wants within this long.
    static let helloTimeout: TimeInterval = 15

    /// The link of the active inbound control session, so this Mac can end it (and hand
    /// its clipboard back over it).
    private(set) var controlledLink: PeerLink?
    /// On-screen "being controlled" badge (+ kill switch) shown while a remote drives us.
    private let badge = ControlBadgeController()
    /// Re-reports this Mac's screen to the controller when monitors change mid-session.
    private let screens = ScreenChangeWatcher()
    private var reportedScreen: ScreenGeometry?

    /// End the control session from the controlled side (kick the controller off).
    func disconnectControlled() {
        if let link = controlledLink { kickedControllers.kick(link.remoteFingerprint) }
        controlledLink?.cancel()
    }
    private var kickedControllers = ControllerKickList()

    private let pathMonitor = NWPathMonitor()
    private var pathMonitorStarted = false
    /// The LAN addresses the listener took; a change in any of them rebinds it.
    private var lastBound: [LANAddress] = []
    private var rebindTask: Task<Void, Never>?

    init(settings: AppSettings) {
        self.settings = settings
        windowShare = WindowShareService(settings: settings)
        // Transport is wired by AppModel (control link, either direction).
        clipboard = ClipboardSync(isEnabled: { settings.clipboardSyncEnabled }) { _, _ in throw LinkError.notReady }
        receiver.onIncoming = { [weak self] link in self?.handleIncoming(link) }
    }

    func startServices() {
        DebugLog.log("services: starting as '\(settings.deviceName)', listen port \(settings.port)")
        discovery.ownServiceName = settings.deviceName
        receiver.start(serviceName: settings.deviceName, port: settings.port)
        lastBound = LocalNetwork.lanInterfaces()
        discovery.start()
        startPathMonitorIfNeeded()
    }

    func restartServices() {
        receiver.stop()
        discovery.stop()
        startServices()
    }

    // MARK: Network rebind

    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.handlePathChange() }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }

    private func handlePathChange() {
        rebindTask?.cancel()
        rebindTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            guard LocalNetwork.lanInterfaces() != self.lastBound else { return }
            DebugLog.log("network: LAN address changed — rebinding listener", .warn)
            self.restartServices()
        }
    }

    // MARK: Incoming sessions

    private func handleIncoming(_ link: PeerLink) {
        Task { @MainActor [weak self] in
            guard let self else { link.cancel(); return }
            do {
                try await link.start()
                try await link.handshake(localName: self.settings.deviceName)
                // Don't let a peer sit on a connection slot after the handshake without asking
                // for anything (24 slots; a stranger could otherwise hold them all).
                link.stream.setReadTimeout(Self.helloTimeout)
                let hello = try await link.receiveSecureObject(SessionHello.self)
                link.stream.setReadTimeout(0)
                DebugLog.log("incoming: \(hello.kind.rawValue) from \(link.remoteName) fp=\(link.remoteFingerprint)")
                switch hello.kind {
                case .control:
                    // Master switch off → refuse outright.
                    guard self.settings.controlEnabled else {
                        try await link.sendSecureObject(ControlAck(
                            accepted: false, reason: "Control is turned off on \(self.settings.deviceName)",
                            version: SessionHello.currentControlVersion))
                        link.cancel(); return
                    }
                    // Too old to run a session with: say so before any approval prompt.
                    guard SessionHello.isSupported(controlVersion: hello.version) else {
                        DebugLog.log("incoming: refused control from \(link.remoteName) — it speaks protocol v\(hello.version), v\(SessionHello.minimumControlVersion) or later needed", .warn)
                        try await link.sendSecureObject(ControlAck(
                            accepted: false, reason: SessionHello.olderControllerReason(thisMac: self.settings.deviceName),
                            version: SessionHello.currentControlVersion))
                        link.cancel(); return
                    }
                    let fp = link.remoteFingerprint
                    guard self.kickedControllers.allows(fp, isReconnect: hello.reconnect == true) else {
                        DebugLog.log("incoming: refused an automatic reconnect from \(link.remoteName) — its session was ended here", .warn)
                        try await link.sendSecureObject(ControlAck(
                            accepted: false, reason: "\(self.settings.deviceName) ended the session. Click Control to connect again.",
                            version: SessionHello.currentControlVersion))
                        link.cancel(); return
                    }
                    // Trust-gate: a trusted peer is accepted silently; an unknown peer needs a
                    // one-time prompt, and accepting trusts it. Never inject input from a
                    // stranger just because the master switch is on.
                    let accepted = self.trust.isTrusted(fp)
                        ? true
                        : await self.requestControlApproval(name: link.remoteName, fingerprint: fp)
                    let screen = accepted ? ScreenGeometry.mainDisplay() : nil
                    try await link.sendSecureObject(ControlAck(
                        accepted: accepted, reason: accepted ? "" : "\(self.settings.deviceName) declined control",
                        version: SessionHello.currentControlVersion, screen: screen,
                        medium: link.localAddress.flatMap(LocalNetwork.medium(of:))?.rawValue))
                    self.reportedScreen = screen
                    guard accepted else {
                        DebugLog.log("incoming: control declined", .warn)
                        link.cancel(); return
                    }
                    if !self.trust.isTrusted(fp) { self.trust.trust(fp, name: link.remoteName) }
                    link.setLowLatency()
                    await self.runControlReceive(link: link)
                case .window:
                    // Only Macs already trusted for control; no new prompt.
                    await self.windowShare.accept(link, trusted: self.trust.isTrusted(link.remoteFingerprint))
                }
            } catch {
                DebugLog.log("incoming: failed — \(error.localizedDescription)", .warn)
                link.cancel()
            }
        }
    }

    private func runControlReceive(link: PeerLink) async {
        let name = link.remoteName
        let replaced = Self.replacesSession(of: controlledLink?.remoteFingerprint, with: link.remoteFingerprint) ? controlledLink : nil
        controlActiveFrom = name
        controlledLink = link
        controlledPath = LinkPath(here: link.localAddress.flatMap(LocalNetwork.medium(of:)))
        replaced?.cancel()      // lets go of anything its dead session left held down
        badge.show(controller: name) { [weak self] in self?.disconnectControlled() }
        clipboard.setActive(true, sessionFingerprint: link.remoteFingerprint)
        DebugLog.log("control: session started from \(name)")
        let injector = ControlInjector()
        screens.start { [weak self] in self?.screensChanged(link: link, injector: injector) }
        await Task.detached(priority: .userInitiated) {
            injector.start()
            defer { injector.stop() }
            do {
                let setup = try await link.receiveSecureObject(ControlSetup.self)
                injector.configureReturn(setup)
                await self.keepArrangement(setup.arrangement, from: name)
                await self.controllerRunsOver(setup.medium.flatMap(LinkMedium.init(rawValue:)), link: link)
                injector.onReturn = { at, zone in _ = link.sendSecureObjectSync(ControlReturn(at: [at.x, at.y], zone: zone)) }
                var stats = ReceiveStats()
                var pulse = ActivityPulse()                 // remote input keeps us awake like local use
                var activity: IOPMAssertionID = 0
                while true {
                    // Auto-detects JSON/binary codec. Out-of-range values are dropped, not injected.
                    guard let event = try await link.receiveControlEvent().sanitizedForInjection() else { continue }
                    if let line = stats.record(isMove: event.kind == .mouseMove,
                                               isControl: event.kind == .ping || event.kind == .hostStats,
                                               at: ControlHost.nowMs() / 1000) {
                        DebugLog.log(line)
                    }
                    if event.kind == .ping {
                        _ = link.sendSecureObjectSync(ControlReturn(pong: event.dx))   // bounce timestamp back
                        continue
                    }
                    if event.kind == .hostStats { continue }
                    if event.kind == .logRequest {          // the controller wants our log
                        Task { @MainActor in
                            guard let log = LogExchange.shared.answer(to: name) else { return }
                            Task.detached { _ = link.sendSecureObjectSync(ControlReturn(log: log)) }   // big: off the main thread
                        }
                        continue
                    }
                    if event.kind == .log {                 // the controller's log, which we asked for
                        if let log = event.log { Task { @MainActor in LogExchange.shared.received(log, from: name) } }
                        continue
                    }
                    if event.kind == .wakeDisplay { DisplayWake.wake(); continue }
                    if event.kind == .edgeSetup {           // the controller re-laid the screens out
                        if let setup = event.setup {
                            injector.configureReturn(setup)
                            await self.keepArrangement(setup.arrangement, from: name)
                        }
                        continue
                    }
                    if event.kind == .clipboard {
                        if let p = event.clipboard {
                            Task { @MainActor [weak self] in self?.clipboard.receive(p, from: link.remoteFingerprint) }
                        }
                        continue
                    }
                    if event.kind == .releaseAll {
                        // Control is going back: hand our clipboard to the controller over this link.
                        Task { @MainActor [weak self] in self?.clipboard.pushNow(reason: "control released") }
                    }
                    injector.apply(event)
                    if event.kind != .releaseAll, pulse.due(at: ControlHost.nowMs() / 1000) {
                        DisplayWake.noteActivity(&activity)
                    }
                }
            } catch {
                injector.releaseAll()
                DebugLog.log("control: session closed — \(error.localizedDescription)", .warn)
            }
        }.value
        // An old session can end late (keepalive reaping a link whose network went away)
        // after a newer one took over — only clear the shared state if it is still ours.
        if controlledLink === link {
            screens.stop()
            clipboard.setActive(false, sessionFingerprint: "")
            controlActiveFrom = nil
            controlledLink = nil
            controlledPath = nil
            badge.hide()
        }
        link.cancel()
        DebugLog.log("control: session ended (\(name))")
    }

    /// The controller said what its end of `link` runs over: now the whole path is known.
    private func controllerRunsOver(_ medium: LinkMedium?, link: PeerLink) {
        guard controlledLink === link else { return }
        controlledPath?.there = medium
        if let name = controlActiveFrom, let line = controlledPath?.summary(other: name) { DebugLog.log("control: \(line)") }
    }

    /// Ask the controlling Mac for its diagnostics log (it comes back as a `.log` event). False
    /// when nothing controls this Mac.
    func requestPeerLog() -> Bool {
        guard let link = controlledLink else { return false }
        Task.detached { _ = link.sendSecureObjectSync(ControlReturn(logRequest: true)) }
        return true
    }

    /// The controller's monitor arrangement (v5), kept to show in Settings. Ignored when it
    /// can't be real.
    private func keepArrangement(_ raw: ArrangementSnapshot?, from name: String) {
        guard let raw else { return }
        guard let a = raw.sanitized else {
            // Say what was wrong with it: this line alone didn't show that the other Mac's
            // displays were asleep (no monitors, an empty tile).
            let tile = raw.tile.prefix(4).map { String(format: "%.0f", $0) }.joined(separator: ", ")
            DebugLog.log("control: ignoring an impossible monitor arrangement from \(name) (\(raw.monitors.count) monitors, tile \(tile))", .warn)
            return
        }
        if settings.controllerArrangement != a { settings.controllerArrangement = a }
        if settings.controllerArrangementFrom != name { settings.controllerArrangementFrom = name }
    }

    /// Monitors changed while being controlled: keep the cursor inside the new desktop, and tell
    /// the controller our new screen so it can re-line the hand-off edge up.
    private func screensChanged(link: PeerLink, injector: ControlInjector) {
        guard controlledLink === link else { return }
        injector.refreshDesktop()
        let screen = ScreenGeometry.mainDisplay()
        guard screen != reportedScreen else { return }
        reportedScreen = screen
        DebugLog.log(String(format: "control: screen changed — now %.0f×%.0f pt, %.0f×%.0f mm; telling the controller",
                            screen.width, screen.height, screen.widthMM, screen.heightMM))
        Task.detached { _ = link.sendSecureObjectSync(ControlReturn(screen: screen)) }   // never block the main thread on the socket
    }

    private func requestControlApproval(name: String, fingerprint: String) async -> Bool {
        // One prompt at a time. A second request used to replace the one on screen, so Allow
        // trusted whoever asked last (and the first connection hung forever).
        guard pendingControlRequest == nil else {
            DebugLog.log("incoming: control request from \(name) declined — another request is waiting for an answer", .warn)
            return false
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let request = ControlApprovalRequest(peerName: name, fingerprint: fingerprint) { ok in
                cont.resume(returning: ok)
            }
            pendingControlRequest = request
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.approvalTimeout * 1_000_000_000))
                guard let self, self.pendingControlRequest === request else { return }
                DebugLog.log("incoming: control request from \(name) not answered — declined", .warn)
                self.resolveControlPending(false)
            }
        }
    }

    func resolveControlPending(_ accepted: Bool) {
        let req = pendingControlRequest
        pendingControlRequest = nil
        req?.resolve(accepted)
    }
}
