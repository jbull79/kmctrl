import Foundation
import AppKit
import CoreGraphics

/// The *controlling* (work) side of KVM. Opens a `.control` session to a peer and, while
/// capturing, forwards local keyboard/mouse to it. Capture uses an in-window `NSEvent`
/// local monitor — no Accessibility / Input Monitoring needed, so it works on a
/// locked-down Mac. Press the release hotkey (⌃⌥⌘) or switch away to drop control.
@MainActor
final class ControlHost: ObservableObject {
    enum State: Equatable { case idle, connecting, connected, capturing }

    /// A control link can't start without the other Mac's address, because the raw socket needs
    /// it. The lookup ran past 4 s on the work Mac, which failed the connect while a retry worked
    /// at once, and it took 8.5 s in a test on the home Mac.
    nonisolated static let connectLookupLimit: TimeInterval = 15

    @Published var state: State = .idle
    /// Trying to get a lost session back. `state` stays `.connecting` throughout, including
    /// between attempts, so Disconnect stays on screen and ends the retries.
    @Published private(set) var reconnecting = false
    private var reconnectAttempt = 0
    private var sessionLocalName = ""
    /// Opens a session's link. Tests replace it to run the session code without a network.
    var dial: @MainActor (Peer, String) async throws -> PeerLink = { peer, localName in
        try await TransportConnector.shared.connect(to: peer, localName: localName,
                                                    lookupLimit: ControlHost.connectLookupLimit)
    }
    /// How long to wait before reconnect attempt `attempt` (the first is 1). The link has only
    /// just gone and most faults are brief, so the first try is at once, then it backs off.
    nonisolated static func reconnectDelay(attempt: Int) -> TimeInterval {
        attempt <= 1 ? 0 : min(pow(2, Double(attempt - 2)), 10)
    }
    @Published var peerName: String?
    /// The peer of the open session (for side channels such as clipboard sync).
    @Published private(set) var currentPeer: Peer?
    /// Identity fingerprint of the connected peer (authenticated at handshake).
    @Published private(set) var peerFingerprint: String?
    /// Supplies the main window for hotkey re-grab (set by AppModel; nil = not shown yet).
    var mainWindowProvider: () -> NSWindow? = { nil }
    /// The controlled Mac handed its clipboard back (over the control link, on release).
    var onClipboardReceived: (ClipboardPayload, String) -> Void = { _, _ in }
    /// Checks the Mac we connected to against the fingerprint pinned for that name (pinning it
    /// the first time). Wired to `TrustStore.checkHost`.
    var hostCheck: (_ name: String, _ fingerprint: String) -> HostPins.Check = { _, _ in .firstUse }
    /// Bumped by every connect and disconnect, so a connect that finishes after Disconnect
    /// was clicked is thrown away instead of going live.
    private var connectGeneration = 0
    /// When we last told the other Mac to release everything (ms, `nowMs`). Its clipboard is
    /// only taken shortly after that — the hand-back — not at any moment it likes.
    private var releaseSentAt = -Double.infinity
    /// Held while connected: no App Nap or timer coalescing on the input path.
    private var activity: NSObjectProtocol?
    private let health = HealthMonitor()
    /// Mirror of "capturing" for the edge watcher's own queue: it doesn't need to poll then.
    /// Shared by every Mac this one drives (see `ControlHub`), so no edge switches while any is.
    private let capturingFlag: LockedFlag
    nonisolated static let clipboardReturnWindowMs = 5_000.0

    /// Hand our clipboard to the controlled Mac over the control link (outbound only — no
    /// inbound connection to this Mac is ever needed).
    func sendClipboard(_ payload: ClipboardPayload) throws {
        guard state == .connected || state == .capturing, link != nil else { throw LinkError.closed }
        var e = ControlEvent(kind: .clipboard); e.clipboard = payload
        sendOnQueue(e)
    }
    @Published var lastError: String?
    /// What the open session runs over, for the icon and window; nil without one.
    @Published private(set) var path: LinkPath?
    /// Opens a second link to the other Mac that is better than the path given, or nil if there is
    /// none. Tests replace these three.
    var dialBetter: @MainActor (Peer, String, LinkPath) async throws -> PeerLink? = { peer, localName, path in
        try await TransportConnector.shared.connectBetter(than: path, to: peer, localName: localName)
    }
    /// What our end of a link runs over.
    var ourMedium: (PeerLink) -> LinkMedium? = { $0.localAddress.flatMap(LocalNetwork.medium(of:)) }
    /// How often a session on Wi-Fi looks for Ethernet. When Ethernet is announced but can't be
    /// reached, the wait doubles each time up to `improveLimit`.
    var improveInterval: TimeInterval = 10
    nonisolated static let improveLimit: TimeInterval = 300
    private var improveWait: TimeInterval = 10
    private var nextImprove = 0.0
    private var improving = false
    /// The link being left while its session moves to a better one. The other Mac closes it as
    /// soon as it takes the new one, and that mustn't read as the session ending.
    private var movingFrom: PeerLink?
    private var movedLinkEnded = false
    /// The link a move was tried from and failed, until when the other Mac closing it counts as
    /// losing it (it let go for a new link that never came up), not as ending the session.
    private var failedMove: (link: ObjectIdentifier, until: Double)?
    /// Round-trip samples aggregated to one Diagnostics line per second.
    private var latency = LatencyStats()

    /// Monotonic clock in ms. `nonisolated` so the off-main flush timer can stamp pings.
    /// Ask the controlled Mac for its diagnostics log (it comes back in `ControlReturn.log`).
    /// False when there's no session.
    func requestPeerLog() -> Bool {
        guard state == .connected || state == .capturing, linkBox.link != nil else { return false }
        sendOnQueue(ControlEvent(kind: .logRequest))
        return true
    }

    /// How a session switches at the edge: edge mode's event tap, the permission-free pointer
    /// watcher, or not at all.
    enum EdgeSwitch: Equatable { case tap, pointerWatch, off }
    /// Edge mode's tap needs Accessibility + Input Monitoring, which an MDM Mac can't grant.
    /// Without them the session falls back to the pointer watcher (when on) instead of nothing.
    nonisolated static func edgeSwitch(edgeMode: Bool, permitted: Bool, pointerWatch: Bool) -> EdgeSwitch {
        if edgeMode && permitted { return .tap }
        return pointerWatch ? .pointerWatch : .off
    }

    nonisolated static func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0 }

    private func recordLatency(_ rtt: Double) {
        if let line = latency.record(rtt: rtt, at: ControlHost.nowMs() / 1000) { DebugLog.log(line) }
    }

    private var link: PeerLink?
    private var monitor: Any?
    private let linkBox = LinkBox()        // lets off-main capture threads send
    private var edge: EdgeCapture?
    /// Set by the UI before connecting. Edge mode uses a global tap (needs Accessibility
    /// + Input Monitoring); window mode (click-to-capture) needs no permissions.
    var edgeModeEnabled = false
    var controlEdge: ScreenEdge = .right     // which edge hands off (set by UI)
    var controlDisplayID: UInt32 = 0         // which monitor's edge (0 = whole desktop)
    /// That monitor itself, so the arrangement still finds it after macOS renumbers displays.
    var controlDisplayIdentity: DisplayIdentity?
    /// Set by the UI before `connect`: switch on the pointer resting at an edge next to the other
    /// Mac (window-mode capture, no event tap), and ask the peer to return control when its
    /// pointer is pushed back across.
    var pointerEdgeSwitch = false
    var returnAtEdge = false
    private var edgeWatcher: DispatchSourceTimer?
    private var edgePanel: EdgeCapturePanel?
    private var edgePanelResign: NSObjectProtocol?
    private var previousApp: NSRunningApplication?
    private var lastRegularApp: NSRunningApplication?   // last ordinary app in front (not KMctrl, not a menu-bar agent)
    private var captureAnchor: CGPoint?                  // where the local pointer is held while capturing
    private var capturedViaEdge = false
    private var edgeModeStale = false           // edge-mode tap is on the old edge until capture ends
    /// Arrangement, set by the UI before `connect`: where the other screen sits on the edge
    /// (mm, nil = centred), and its last-known size. `onRemoteScreen` reports the real size.
    var handoffOffsetMM: Double?
    var remoteScreenFallback: ScreenGeometry?
    var onRemoteScreen: ((ScreenGeometry) -> Void)?
    private var handoff: HandoffLayout?         // this session's monitors, the other screen, every way across
    private var enteredPortal: Int?             // the way this capture went across
    private var remoteScreen: ScreenGeometry?   // the other Mac's screen, as last reported
    private let screens = ScreenChangeWatcher() // re-lays the edge out when our monitors change
    private var pendingEntry: CGPoint?          // where to put the remote pointer on an edge switch
    private var returnLanding: CGPoint?         // where to put ours when the peer hands back
    /// How often coalesced mouse moves go out.
    nonisolated static let flushIntervalMs = 8
    /// Live multiplier on forwarded mouse deltas (mirrors AppSettings.mouseSensitivity).
    var mouseSensitivity = 1.0

    // Mouse-move coalescing — accumulate deltas in a lock-guarded buffer, flushed on a
    // precise off-main timer so the cursor stream has a steady cadence (no Task.sleep /
    // main-actor jitter, which caused stutter).
    private let moveBuffer = MoveBuffer()
    private let inputLag = InputLagMeter()   // main-thread delivery lag of captured input
    private let flushQueue = DispatchQueue(label: "netcatch.control.flush", qos: .userInteractive)
    private var flushTimer: DispatchSourceTimer?
    /// Is the other Mac still answering? Pings it while idle too, and gives the link up when
    /// nothing comes back, even though the socket looks open.
    private var watchdog = LinkWatchdog(now: 0)
    private var watchdogTimer: DispatchSourceTimer?

    /// Brief on-screen "press ⌃⌥⌘ to release" hint shown when capture begins.
    private let hint = CaptureHintController()

    // MARK: Several Macs (set by ControlHub)

    /// The other controlled Macs' screens, for the ways straight across to them.
    var neighbours: () -> [HandoffNeighbour] = { [] }
    /// Pushed through a side that touches another controlled Mac: go on to it, entering there.
    var onHop: ((_ to: String, _ entry: CGPoint) -> Void)?
    /// Whether that Mac can take over now. If not, the push hands control back here as usual.
    var canHop: (String) -> Bool = { _ in false }
    /// About to capture: any other Mac being driven lets go first.
    var willCapture: (() -> Void)?
    /// The hand-off was laid out again: this Mac's screen may have moved.
    var onLayout: (() -> Void)?
    /// This Mac's screen among our monitors, while there is a session and our displays are awake.
    var currentTile: CGRect? {
        guard state != .idle, let h = handoff, !h.displaysAsleep else { return nil }
        return h.tile
    }
    var currentRemoteScreen: ScreenGeometry? { remoteScreen }
    /// A hop into this Mac is waiting for the capture panel to take focus.
    private var hopPending = false

    init(capturing: LockedFlag = LockedFlag()) {
        capturingFlag = capturing
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleResignActive() }
        }
        // macOS only honours the pointer lock while KMctrl is the frontmost app. An edge switch
        // takes the keyboard with a non-activating panel and then asks to come to the front;
        // once it does, put the pointer back where capture began and lock it again.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .capturing else { return }
                DebugLog.log("control host: became active during capture — re-locking the pointer")
                if self.capturedViaEdge {
                    self.edgePanel?.makeKey()
                    if let a = self.captureAnchor { CGWarpMouseCursorPosition(a) }
                }
                CGAssociateMouseAndMouseCursorPosition(0)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular, app != NSRunningApplication.current else { return }
            Task { @MainActor in self?.lastRegularApp = app }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .capturing else { return }
                DebugLog.log("control host: active Space changed during capture (system swipe gesture?) — \(self.edgeDiagnostics())", .warn)
                // Bring the capture panel onto the new Space and take the pointer lock again.
                if self.capturedViaEdge, let panel = self.edgePanel {
                    panel.orderFrontRegardless()
                    panel.makeKey()
                    CGAssociateMouseAndMouseCursorPosition(0)
                }
            }
        }
    }

    /// Window mode needs focus; edge mode uses a global tap, so it never drops on deactivate.
    /// A Magic Mouse / trackpad *system* swipe can switch Space and briefly deactivate us —
    /// only end capture if we are still inactive after a short grace period, so a gesture
    /// flicker keeps control while a real ⌘-Tab away still releases it.
    private func handleResignActive() {
        guard state == .capturing, !edgeModeEnabled else { return }
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        DebugLog.log("control host: resigned active during capture (front: \(front)) — grace check in 250 ms", .warn)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.state == .capturing else { return }
            if NSApp.isActive {
                DebugLog.log("control host: re-activated within grace — capture kept")
            } else {
                DebugLog.log("control host: still inactive after grace — releasing", .warn)
                self.endCapture()
            }
        }
    }

    /// Pin our ordinary windows to every Space for the duration of capture so a system
    /// swipe that switches Space does not leave the window (and our active status) behind.
    private var savedCollectionBehavior: [(NSWindow, NSWindow.CollectionBehavior)] = []
    private func pinWindowsToAllSpaces(_ pin: Bool) {
        if pin {
            savedCollectionBehavior = NSApp.windows
                .filter { !($0 is NSPanel) && $0.isVisible }
                .map { ($0, $0.collectionBehavior) }
            for (w, _) in savedCollectionBehavior {
                // Only the all-Spaces bit. `.fullScreenAuxiliary` conflicts with the
                // `.fullScreenPrimary` SwiftUI windows carry and older AppKit raises on the
                // combination (suspected 0.8.0 crash on capture). `.moveToActiveSpace` is
                // mutually exclusive with `.canJoinAllSpaces`, so clear it first.
                var b = w.collectionBehavior
                b.remove(.moveToActiveSpace)
                b.insert(.canJoinAllSpaces)
                w.collectionBehavior = b
            }
        } else {
            for (w, b) in savedCollectionBehavior { w.collectionBehavior = b }
            savedCollectionBehavior = []
        }
    }

    // MARK: Connect

    func connect(to peer: Peer, localName: String) {
        guard state == .idle else { return }
        sessionLocalName = localName
        open(peer)
    }

    private func open(_ peer: Peer) {
        state = .connecting; peerName = peer.name; currentPeer = peer; lastError = nil
        connectGeneration &+= 1
        let generation = connectGeneration
        let localName = sessionLocalName
        let isReconnect = reconnecting
        Task { [weak self] in
            guard let self else { return }
            var opened: PeerLink?          // closed on any failure below, so it never leaks
            do {
                let link = try await self.dial(peer, localName)
                opened = link
                guard self.connectGeneration == generation else { link.cancel(); return }   // Disconnect clicked meanwhile
                // Is this the Mac we paired with under that name? Anything else would receive
                // every key we type, so refuse it before sending anything.
                switch self.hostCheck(peer.name, link.remoteFingerprint) {
                case .match: break
                case .firstUse:
                    DebugLog.log("control host: first connection to \(peer.name) — remembering its fingerprint \(link.remoteFingerprint)")
                case .mismatch(let expected):
                    link.cancel()
                    self.lastError = "The Mac answering as “\(peer.name)” is not the one you paired with (fingerprint \(link.remoteFingerprint), expected \(expected)). If you reinstalled it, remove it under Settings → Trusted Macs and connect again."
                    self.stopReconnecting()
                    self.state = .idle
                    DebugLog.log("control host: refused \(peer.name) — fingerprint \(link.remoteFingerprint) does not match the pinned \(expected)", .error)
                    return
                }
                try await link.sendSecureObject(SessionHello(kind: .control, version: SessionHello.currentControlVersion,
                                                             reconnect: isReconnect ? true : nil))
                // Wait for the peer to accept before we ever capture / hijack the cursor.
                let ack = try await link.receiveSecureObject(ControlAck.self)
                guard self.connectGeneration == generation else { link.cancel(); return }
                guard ack.accepted else {
                    link.cancel()
                    self.lastError = ack.reason.isEmpty ? "\(peer.name) is not accepting control." : ack.reason
                    self.stopReconnecting()     // a real answer: asking again would be wrong
                    self.state = .idle
                    DebugLog.log("control host: peer refused — \(self.lastError ?? "")", .warn)
                    return
                }
                // One version check for the whole session: below the minimum, refuse rather than
                // run with features the other Mac can't take.
                guard SessionHello.isSupported(controlVersion: ack.version) else {
                    link.cancel()
                    self.lastError = SessionHello.olderControlledReason(other: peer.name)
                    self.stopReconnecting()
                    self.state = .idle
                    DebugLog.log("control host: refused \(peer.name) — it speaks protocol v\(ack.version), v\(SessionHello.minimumControlVersion) or later needed", .error)
                    return
                }
                self.peerFingerprint = link.remoteFingerprint
                // Safe permission reads only — probing a live tap on an MDM Mac can get us killed.
                let edgeSwitch = Self.edgeSwitch(edgeMode: self.edgeModeEnabled,
                                                 permitted: AXIsProcessTrusted() && CGPreflightListenEventAccess(),
                                                 pointerWatch: self.pointerEdgeSwitch)
                if self.edgeModeEnabled && edgeSwitch != .tap {
                    self.edgeModeEnabled = false        // this session runs as window mode
                    if edgeSwitch == .pointerWatch {
                        DebugLog.log("control host: edge mode lacks Accessibility / Input Monitoring — using the pointer edge switch", .warn)
                    } else {
                        self.lastError = "Edge mode needs Accessibility + Input Monitoring (grant them in Settings → Control)."
                        DebugLog.log("control host: edge mode lacks Accessibility / Input Monitoring — window mode only", .warn)
                    }
                }
                link.setLowLatency()        // ask Wi-Fi not to batch our input frames
                let reported = ack.screen.flatMap { $0.isPlausible ? $0 : nil }   // a bad size used to crash Settings
                if let s = reported { self.onRemoteScreen?(s) }
                var setup = self.layOutHandoff(remote: reported ?? self.remoteScreenFallback ?? .assumedRemote)
                let medium = self.ourMedium(link)
                setup.medium = medium?.rawValue
                try await link.sendSecureObject(setup)
                guard self.connectGeneration == generation else { link.cancel(); return }
                self.link = link
                self.linkBox.link = link
                self.path = LinkPath(here: medium, there: ack.medium.flatMap(LinkMedium.init(rawValue:)))
                self.improveWait = self.improveInterval
                self.nextImprove = Self.nowMs() / 1000 + self.improveInterval
                let attempts = self.reconnectAttempt
                self.stopReconnecting()
                self.state = .connected
                if isReconnect { DebugLog.log("control host: reconnected to \(peer.name) (attempt \(attempts))") }
                self.activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "Forwarding keyboard and mouse to \(peer.name)")
                self.health.start()
                switch edgeSwitch {
                case .tap: self.startEdgeMode()
                case .pointerWatch: self.startEdgeWatcher()
                case .off: break
                }
                self.startReturnReader(link: link)
                self.startWatchdog(on: link)
                self.screens.start { [weak self] in self?.screensChanged(remote: nil) }
                DebugLog.log("control host: connected to \(peer.name) (protocol v\(ack.version))")
                if let line = self.path?.summary(other: peer.name) { DebugLog.log("control host: \(line)") }
            } catch {
                opened?.cancel()
                guard self.connectGeneration == generation else { return }   // already disconnected
                if self.reconnecting {
                    DebugLog.log("control host: reconnect attempt \(self.reconnectAttempt) failed — \(error.localizedDescription)", .warn)
                    self.retryConnect(to: peer)
                    return
                }
                self.lastError = error.localizedDescription
                self.state = .idle
                DebugLog.log("control host: connect failed — \(error.localizedDescription)", .error)
            }
        }
    }

    func disconnect() {
        if state != .idle { DebugLog.log("control host: disconnect (was \(state))") }
        connectGeneration &+= 1                      // a connect still in flight must not go live
        let wasCapturing = state == .capturing
        endCapture()
        edge?.stop(); edge = nil; edgeModeStale = false
        stopEdgeWatcher()
        watchdogTimer?.cancel(); watchdogTimer = nil
        screens.stop()
        if edgePanel != nil { tearDownEdgePanel(restoreFocus: false) }
        handoff = nil; remoteScreen = nil; pendingEntry = nil; returnLanding = nil; enteredPortal = nil
        let old = link
        link = nil
        linkBox.link = nil
        path = nil
        state = .idle; peerName = nil; currentPeer = nil; peerFingerprint = nil
        latency = LatencyStats()
        stopReconnecting()
        health.stop()
        if wasCapturing, let old {
            // Let the queued releaseAll go out and give the peer a moment to hand its
            // clipboard back over the same link before we tear it down.
            flushQueue.async { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { old.cancel() } }
        } else {
            old?.cancel()
        }
    }

    /// A session has ended. A lost link comes back by itself; one the other Mac closed stays
    /// closed. A stale reader or a write already queued on an old link must not touch a newer
    /// session or the retries, so nothing happens unless `link` is still the current one.
    /// Capture isn't resumed afterwards: the keyboard stays on this Mac until you switch again.
    private func linkEnded(_ link: PeerLink, lost: Bool) {
        if movingFrom === link { movedLinkEnded = true; return }
        guard self.link === link, state != .idle else { return }
        let lost = lost || (failedMove.map { $0.link == ObjectIdentifier(link) && Self.nowMs() < $0.until } ?? false)
        guard lost, let peer = currentPeer else { disconnect(); return }
        DebugLog.log("control host: lost the link to \(peer.name) — reconnecting", .warn)
        disconnect()                 // gives the pointer back now, not after the retries
        reconnecting = true
        // KMctrl is usually in the background by now, where App Nap would delay the retries.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Reconnecting to \(peer.name)")
        state = .connecting; peerName = peer.name; currentPeer = peer
        retryConnect(to: peer)
    }

    private func retryConnect(to peer: Peer) {
        reconnectAttempt += 1
        let generation = connectGeneration
        let delay = Self.reconnectDelay(attempt: reconnectAttempt)
        DebugLog.log("control host: reconnect attempt \(reconnectAttempt) in \(Int(delay)) s")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.connectGeneration == generation else { return }   // Disconnect clicked
            self.open(peer)
        }
    }

    private func stopReconnecting() {
        reconnecting = false
        reconnectAttempt = 0
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }

    /// A write to `link` failed, so the socket is dead. Often the first sign, since control sends
    /// all the time. The other Mac closing on purpose reaches the reader before any write fails.
    func sendFailed(on link: PeerLink) { linkEnded(link, lost: true) }

    /// Send a discrete event (click/key/releaseAll) on the flush queue, flushing any
    /// pending mouse move first so it stays correctly positioned. Synchronous write — no
    /// async send-task that would batch frames and clump them on the wire.
    private func sendOnQueue(_ event: ControlEvent) {
        let buf = moveBuffer; let box = linkBox
        flushQueue.async { [weak self] in
            guard let link = box.link else { return }
            if let move = buf.takeEvent() { _ = link.sendControlEventSync(move) }
            if !link.sendControlEventSync(event) {
                DebugLog.log("control host: send of \(event.kind.rawValue) failed", .error)
                Task { @MainActor in self?.sendFailed(on: link) }
            }
        }
    }

    /// Place the other screen among our monitors (arrangement + physical sizes), find every edge
    /// that leads to it, and return the setup that arms the other Mac's matching ways back and
    /// tells it the arrangement.
    private func layOutHandoff(remote: ScreenGeometry) -> ControlSetup {
        // Find the hand-off monitor by what it is, not its display number, which macOS can change.
        // One that is unplugged falls back to the main display until it's back; the saved
        // arrangement itself is never changed here.
        let monitors = HandoffMonitor.current()
        let found = HandoffAnchor.resolve(saved: controlDisplayIdentity, savedID: controlDisplayID, among: monitors)
        let wanted = controlDisplayIdentity?.name ?? "display \(controlDisplayID)"
        if monitors.isEmpty {
            DebugLog.log("control host: this Mac's displays are asleep — the hand-off edge is set when they wake")
        } else if found == nil, controlDisplayIdentity != nil {
            DebugLog.log("control host: hand-off monitor \(wanted) isn't connected — using the main display until it's back", .warn)
        } else if let found, found != controlDisplayID {
            DebugLog.log("control host: hand-off monitor \(wanted) is now display \(found) (saved as \(controlDisplayID))")
        }
        let id = found ?? CGMainDisplayID()
        let layout = HandoffLayout(monitors: monitors, remote: remote, anchorID: id,
                                   edge: controlEdge, offsetMM: handoffOffsetMM, neighbours: neighbours())
        handoff = layout
        remoteScreen = remote
        for h in layout.hops {
            DebugLog.log(String(format: "control host: straight on to %@ through the %@ side, %.0f–%.0f pt",
                                h.neighbour, h.side.rawValue, h.span.lowerBound, h.span.upperBound))
        }
        let names = Dictionary(layout.monitors.map { ($0.id, $0.name.isEmpty ? "display \($0.id)" : $0.name) },
                               uniquingKeysWith: { a, _ in a })
        for p in layout.portals {
            DebugLog.log(String(format: "control host: hand-off at %@'s %@ edge, %.0f–%.0f pt (other screen %.0f×%.0f mm)",
                                names[p.displayID] ?? "?", p.edge.rawValue, p.span.lowerBound, p.span.upperBound,
                                remote.widthMM, remote.heightMM))
        }
        if layout.isBetweenMonitors { DebugLog.log("control host: the other screen sits between two monitors — crossing that seam switches") }
        let armReturn = edgeModeEnabled || returnAtEdge
        onLayout?()
        return ControlSetup(hostEdge: controlEdge, autoReturn: armReturn,
                            returnArea: armReturn ? remote : nil,
                            returnZones: armReturn ? layout.returnZones : nil,
                            arrangement: layout.snapshot())
    }

    /// Either Mac's monitors changed mid-session (`remote` = the other Mac's new screen, nil =
    /// ours changed).
    private func screensChanged(remote: ScreenGeometry?) {
        if let remote { onRemoteScreen?(remote) }
        relayOut(remote: remote, because: remote == nil ? "this Mac's screens changed"
                                                        : "\(peerName ?? "the other Mac")'s screens changed")
    }

    /// The arrangement was edited in Settings (screen slid along the edge, edge or monitor
    /// changed): take it now, and re-lay out an open session with it.
    func arrangementChanged(edge: ScreenEdge, displayID: UInt32, identity: DisplayIdentity?, offsetMM: Double?) {
        guard edge != controlEdge || displayID != controlDisplayID || identity != controlDisplayIdentity
                || offsetMM != handoffOffsetMM else { return }
        controlEdge = edge; controlDisplayID = displayID; controlDisplayIdentity = identity; handoffOffsetMM = offsetMM
        relayOut(because: "arrangement changed in Settings")
    }

    /// Re-lay the hand-off edge out mid-session (`remote` = the other Mac's new screen, nil = as
    /// before), re-arm the other Mac's return stretch, and move the edge watcher / tap to it.
    private func relayOut(remote: ScreenGeometry? = nil, because why: String) {
        guard state != .idle, let current = remoteScreen else { return }
        // Displays going to sleep look like every monitor being unplugged. Keep the edge as it
        // is: nobody can reach it, and waking them re-lays it out.
        guard !HandoffMonitor.current().isEmpty else {
            if let remote { remoteScreen = remote }
            DebugLog.log("control host: \(why), but this Mac's displays are asleep — keeping the hand-off edge until they wake")
            return
        }
        DebugLog.log("control host: \(why) — re-laying out the hand-off edge")
        let setup = layOutHandoff(remote: remote ?? current)
        sendOnQueue(ControlEvent(kind: .edgeSetup, setup: setup))
        if edgeModeEnabled {
            if state == .capturing { edgeModeStale = true } else { restartEdgeMode() }
        } else if pointerEdgeSwitch {
            startEdgeWatcher()
        }
    }

    /// Another controlled Mac's screen moved, came or went: the ways straight across change.
    func neighboursChanged() {
        guard state == .connected || state == .capturing else { return }
        relayOut(because: "the other Macs' screens changed")
    }

    private func restartEdgeMode() {
        edgeModeStale = false
        edge?.stop(); edge = nil
        startEdgeMode()
    }

    /// Read return signals from the client (its cursor reached the return edge) → take
    /// control back to this Mac.
    private func startReturnReader(link: PeerLink) {
        Task { [weak self] in
            var lost = false
            while true {
                let r: ControlReturn
                do {
                    r = try await link.receiveSecureObject(ControlReturn.self)
                } catch let e as DecodingError {
                    DebugLog.log("control host: ignoring undecodable frame from peer — \(e)", .warn)
                    continue                                              // link is fine, frame wasn't
                } catch {
                    DebugLog.log("control host: return reader ended — \(error.localizedDescription)", .warn)
                    if case LinkError.lost = error { lost = true }
                    break
                }
                let heardAt = ControlHost.nowMs() / 1000
                await MainActor.run { if self?.link === link { self?.watchdog.heard(at: heardAt) } }
                if let sent = r.pong {
                    let rtt = ControlHost.nowMs() - sent                 // same host clock → no sync needed
                    // Idle pings only prove the link: one latency line per heartbeat is noise.
                    await MainActor.run { if self?.state == .capturing { self?.recordLatency(rtt) } }
                } else if let screen = r.screen {
                    guard screen.isPlausible else {
                        DebugLog.log("control host: ignoring an impossible screen size from the peer", .warn); continue
                    }
                    await MainActor.run { self?.screensChanged(remote: screen) }
                } else if let log = r.log {
                    await MainActor.run { LogExchange.shared.received(log, from: link.remoteName) }
                } else if r.logRequest == true {
                    await MainActor.run {
                        guard let self, self.state == .connected || self.state == .capturing,
                              let log = LogExchange.shared.answer(to: link.remoteName) else { return }
                        self.sendOnQueue(ControlEvent(kind: .log, log: log))
                    }
                } else if let payload = r.clipboard {
                    await MainActor.run {
                        guard let self else { return }
                        // Only the hand-back right after control returns, never at random.
                        guard ControlHost.nowMs() - self.releaseSentAt < Self.clipboardReturnWindowMs else {
                            DebugLog.log("control host: ignored a clipboard push from the peer outside a hand-back", .warn); return
                        }
                        self.onClipboardReceived(payload, link.remoteFingerprint)
                    }
                } else if r.isReturnSignal {
                    let at = r.at.flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
                    let zone = r.zone
                    await MainActor.run {
                        // One that arrives after capture ended is late, not a new hand-back:
                        // it mustn't set the next landing.
                        guard let self, self.state == .capturing else { return }
                        // Pushed through the side that touches another controlled Mac: straight on.
                        if let g = self.handoff, let h = g.returnHop(zone: zone), self.canHop(g.hops[h].neighbour),
                           let entry = g.hopEntry(h, leaving: at ?? CGPoint(x: g.remote.rect.midX, y: g.remote.rect.midY)) {
                            let to = g.hops[h].neighbour
                            DebugLog.log("control host: \(self.peerName ?? "the other Mac") handed straight on to \(to)")
                            self.leaveForHop()
                            self.onHop?(to, entry)
                            return
                        }
                        DebugLog.log("control host: peer signalled return of control")
                        // Land our pointer where theirs crossed back, on the monitor that way leads to.
                        if let at, let g = self.handoff, let i = g.returnPortal(zone: zone) {
                            self.returnLanding = g.returnPoint(portal: i, leaving: at)
                        }
                        self.endCapture()
                    }
                }
            }
            // The peer is gone: release capture and the cursor now, don't wait for the next
            // mouse move to discover the dead socket.
            let wasLost = lost
            await MainActor.run { self?.linkEnded(link, lost: wasLost) }
        }
    }

    /// Once a second: give the link up if the other Mac stopped answering, and ping it while
    /// idle so a dead link shows before the pointer is pushed into it. Every controlled
    /// version answers pings at any time, without counting them as activity.
    private func startWatchdog(on link: PeerLink) {
        watchdogTimer?.cancel()
        watchdog = LinkWatchdog(now: Self.nowMs() / 1000)
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        t.setEventHandler { [weak self, weak link] in
            Task { @MainActor in
                guard let self, let link else { return }
                self.watchdogTick(link)
            }
        }
        t.resume()
        watchdogTimer = t
    }

    private func watchdogTick(_ link: PeerLink) {
        guard self.link === link, state == .connected || state == .capturing else { return }
        let now = Self.nowMs() / 1000
        if let silent = watchdog.check(at: now, capturing: state == .capturing) {
            DebugLog.log(String(format: "control host: nothing back from %@ for %.1f s though the connection looks open — treating it as lost",
                                peerName ?? "the other Mac", silent), .warn)
            linkEnded(link, lost: true)
            return
        }
        if state == .connected, watchdog.heartbeatDue(at: now) {
            sendOnQueue(ControlEvent(kind: .ping, dx: Self.nowMs()))
        }
        improvePath(from: link, at: now)
    }

    // MARK: Moving to Ethernet

    private enum Improvement { case nothingBetter, busy, moved, failed }

    /// On Wi-Fi, look every `improveInterval` for a way with Ethernet in it, and move the open
    /// session there.
    private func improvePath(from link: PeerLink, at now: Double) {
        guard !improving, let path, path.usesWiFi, now >= nextImprove, let peer = currentPeer else { return }
        improving = true
        let generation = connectGeneration
        Task { [weak self] in
            guard let self else { return }
            let result = await self.moveToBetterPath(than: path, from: link, peer: peer, generation: generation)
            self.improving = false
            guard self.connectGeneration == generation else { return }
            switch result {
            case .nothingBetter, .busy: self.improveWait = self.improveInterval
            case .moved, .failed: self.improveWait = min(self.improveWait * 2, Self.improveLimit)
            }
            self.nextImprove = Self.nowMs() / 1000 + self.improveWait
        }
    }

    /// The new link is opened and checked first, while the old one carries on. Only then does the
    /// session move: the other Mac swaps sessions when the same controller comes back, so this
    /// works with every version. Input made in that moment waits on `flushQueue` and goes out on
    /// the new link.
    private func moveToBetterPath(than path: LinkPath, from old: PeerLink, peer: Peer, generation: Int) async -> Improvement {
        var opened: PeerLink?
        func isCurrent() -> Bool { connectGeneration == generation && link === old }
        do {
            // Before dialling too: someone typing, or sleeping displays, shouldn't have the
            // other Mac answering a connection every few seconds that comes to nothing.
            guard await quietMoment(while: isCurrent) else { return .busy }
            guard let new = try await dialBetter(peer, sessionLocalName, path) else { return .nothingBetter }
            opened = new
            guard new.remoteFingerprint == peerFingerprint else {
                DebugLog.log("control host: the Mac answering on the other address isn't \(peer.name) — staying on Wi-Fi", .error)
                new.cancel(); return .failed
            }
            guard await quietMoment(while: isCurrent) else { new.cancel(); return .busy }
        } catch {
            DebugLog.log("control host: couldn't move \(peer.name) off Wi-Fi — \(error.localizedDescription)", .warn)
            return .failed
        }
        guard let new = opened else { return .failed }

        movingFrom = old; movedLinkEnded = false
        flushQueue.suspend()
        var moved = false
        do {
            new.stream.setReadTimeout(Self.moveTimeout)
            try await new.sendSecureObject(SessionHello(kind: .control, version: SessionHello.currentControlVersion, reconnect: true))
            let ack = try await new.receiveSecureObject(ControlAck.self)
            new.stream.setReadTimeout(0)
            guard ack.accepted, SessionHello.isSupported(controlVersion: ack.version) else { throw LinkError.rejected }
            new.setLowLatency()
            if isCurrent() {
                let medium = ourMedium(new)
                let reported = ack.screen.flatMap { $0.isPlausible ? $0 : nil }
                var setup = layOutHandoff(remote: reported ?? remoteScreen ?? .assumedRemote)
                setup.medium = medium?.rawValue
                try await new.sendSecureObject(setup)
                if isCurrent() {
                    link = new
                    linkBox.link = new
                    self.path = LinkPath(here: medium, there: ack.medium.flatMap(LinkMedium.init(rawValue:)))
                    latency = LatencyStats()
                    startReturnReader(link: new)
                    startWatchdog(on: new)
                    moved = true
                }
            }
        } catch {
            DebugLog.log("control host: couldn't move \(peer.name) off Wi-Fi — \(error.localizedDescription)", .warn)
        }
        movingFrom = nil
        flushQueue.resume()
        if moved {
            old.cancel()
            DebugLog.log("control host: moved the session to \(peer.name) — \(self.path?.summary(other: peer.name) ?? "path unknown")")
            return .moved
        }
        new.cancel()
        // The other Mac may have let the old link go for the new one, or be about to.
        failedMove = (ObjectIdentifier(old), Self.nowMs() + Self.moveTimeout * 1000)
        if movedLinkEnded { linkEnded(old, lost: true) }
        return .failed
    }

    /// How long the other Mac may take to accept the move; input waits meanwhile.
    nonisolated static let moveTimeout: TimeInterval = 2
    /// How long to wait for a pause in the typing and pointing before trying again later. The
    /// other Mac gives an open connection 15 s to say what it wants.
    nonisolated static let quietLimit: TimeInterval = 8

    /// Nothing held down and no input for half a second, or not driving at all: moving then can't
    /// drop a drag or a held key. Displays must be awake to lay the hand-off out.
    var canMoveNow: (_ capturing: Bool) -> Bool = { capturing in
        guard !HandoffMonitor.current().isEmpty else { return false }
        guard capturing else { return true }
        let anyInput = CGEventType(rawValue: ~0)!
        return NSEvent.pressedMouseButtons == 0
            && NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            && CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput) >= 0.5
    }

    private func quietMoment(while isCurrent: () -> Bool) async -> Bool {
        let deadline = Self.nowMs() + Self.quietLimit * 1000
        while isCurrent(), Self.nowMs() < deadline {
            if canMoveNow(state == .capturing) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// Start edge-bump capture (global tap). Forwarding feeds the same buffer + sync send
    /// path as window mode.
    private func startEdgeMode() {
        let buf = moveBuffer; let box = linkBox; let q = flushQueue
        let edge = EdgeCapture(
            portals: handoff?.portals ?? [], busy: capturingFlag,
            forwardMove: { dx, dy, flags in buf.add(dx: dx, dy: dy, flags: flags) },
            forwardDiscrete: { ce in
                q.async {
                    guard let link = box.link else { return }
                    if let move = buf.takeEvent() { _ = link.sendControlEventSync(move) }
                    _ = link.sendControlEventSync(ce)
                }
            },
            onBegin: { [weak self] hit in Task { @MainActor in self?.edgeModeBegan(hit) } },
            onEnd:   { [weak self] in Task { @MainActor in self?.endCapture() } }
        )
        if edge.start() {
            self.edge = edge
            DebugLog.log("control host: edge mode active — bump an edge next to the other Mac to control (\(handoff?.portals.count ?? 0) ways across)")
        } else {
            self.lastError = "Edge mode needs Accessibility + Input Monitoring (grant them in Settings → Control)."
            DebugLog.log("control host: edge tap failed (permissions?)", .error)
        }
    }

    /// Edge mode's tap saw the pointer go across: put the other Mac's pointer at the matching
    /// place, then capture.
    private func edgeModeBegan(_ hit: PortalHit) {
        guard state == .connected else { return }
        enteredPortal = hit.portal
        if let g = handoff {
            let e = g.entryPoint(portal: hit.portal, along: hit.along)
            sendOnQueue(ControlEvent(kind: .enterAt, dx: e.x, dy: e.y))
        }
        enterCapture()
    }

    // MARK: Capture

    /// Window mode: user clicked the capture area.
    func beginCapture() {
        guard state == .connected, link != nil else { return }   // never hijack without a live session
        installMonitor()
        enterCapture()
    }

    func endCapture() {
        guard state == .capturing else { return }
        leaveCapture(warpInsideEdge: edgeModeEnabled || capturedViaEdge)
        if edgeModeStale { restartEdgeMode() }   // arrangement changed while we were away
    }

    /// Going straight on to another controlled Mac: let go of this one without giving the pointer
    /// or focus back here, since the next capture takes them at once.
    private func leaveForHop() {
        guard state == .capturing else { return }
        // Still moved off this Mac's edge: left there, it would switch straight back here.
        leaveCapture(warpInsideEdge: true, hop: true)
        if edgeModeStale { restartEdgeMode() }
    }

    /// Another controlled Mac handed straight on to this one: capture now, its pointer entering at
    /// `entry` (its points). The hub holds the shared capturing flag meanwhile, so no edge
    /// watcher switches in the gap.
    func hopIn(entry: CGPoint) {
        guard state == .connected else { capturingFlag.value = false; return }
        if edgeModeEnabled, let edge {
            enteredPortal = nil
            sendOnQueue(ControlEvent(kind: .enterAt, dx: entry.x, dy: entry.y))
            edge.capture()
            enterCapture()
        } else {
            hopPending = true
            edgeHandoff(entry: entry, portal: nil, display: CGMainDisplayID())
        }
    }

    /// A hop that couldn't take focus: let the edge watchers run again.
    private func hopFailed() {
        guard hopPending else { return }
        hopPending = false
        if state != .capturing { capturingFlag.value = false }
    }

    /// Ask the controlled Mac to wake its display. Sent automatically when capture begins and
    /// on demand from the UI.
    func wakeRemoteDisplay() {
        guard state == .connected || state == .capturing else { return }
        sendOnQueue(ControlEvent(kind: .wakeDisplay))
    }

    private var lastCaptureEnd: Date?

    /// Hotkey entry point: re-enter capture on an open session. Ignored for 400 ms after a
    /// release, because ⌃⌥⌘K pressed *while* capturing releases on the modifiers first and
    /// the K would otherwise immediately re-capture.
    func regrab() {
        // While capturing, the hotkey is a guaranteed release: Carbon hotkeys fire at system
        // level even when a Keychain/security dialog has stolen keyboard focus and the
        // ⌃⌥⌘ chord can no longer reach our event monitor.
        if state == .capturing {
            DebugLog.log("control host: release via \(HotkeyMonitor.label)")
            endCapture(); return
        }
        guard state == .connected else { return }
        if let t = lastCaptureEnd, Date().timeIntervalSince(t) < 0.4 { return }
        guard let window = mainWindowProvider() else {
            DebugLog.log("control host: re-grab ignored — main window not available", .warn); return
        }
        // Bring the main window back (it stays alive when closed) and activate. Activation
        // is asynchronous, so capture only once the app is actually active.
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        waitForActivation(attempts: 10) { [weak self] active in
            guard let self, self.state == .connected else { return }
            guard active else {
                DebugLog.log("control host: re-grab aborted — app did not become active", .warn); return
            }
            // Put the cursor inside our window so mouse events are routed to KMctrl, like a
            // click on the capture area would. AppKit → CG coordinates (flip on the primary).
            let f = window.frame
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            CGWarpMouseCursorPosition(CGPoint(x: f.midX, y: primaryHeight - f.midY))
            self.beginCapture()
            DebugLog.log("control host: re-grab via \(HotkeyMonitor.label)")
        }
    }

    // MARK: Edge hand-off spike (no event tap)

    /// Poll the pointer (readable with no permissions) and switch when it rests on, or crosses,
    /// any stretch of edge that leads to the other screen.
    private func startEdgeWatcher() {
        stopEdgeWatcher()
        guard let layout = handoff, !layout.portals.isEmpty else {
            if handoff?.displaysAsleep == true {
                DebugLog.log("control host: edge switch waits for this Mac's displays to wake")
            } else {
                DebugLog.log("control host: edge switch off — the other screen doesn't touch any monitor edge in the arrangement", .warn)
            }
            return
        }
        let portals = layout.portals
        let capturing = capturingFlag
        var watch = PortalWatch()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "kmctrl.edge-watch", qos: .userInitiated))
        t.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            guard !capturing.value else { watch.forget(); return }          // idle while capturing
            guard let p = CGEvent(source: nil)?.location else { return }
            let held = [CGMouseButton.left, .right, .center].contains { CGEventSource.buttonState(.combinedSessionState, button: $0) }
            if let hit = watch.update(point: p, buttonsHeld: held, portals: portals, now: ProcessInfo.processInfo.systemUptime) {
                let entry = layout.entryPoint(portal: hit.portal, along: hit.along)
                let display = portals[hit.portal].displayID
                Task { @MainActor in self?.edgeHandoff(entry: entry, portal: hit.portal, display: display) }
            }
        }
        t.resume()
        edgeWatcher = t
        DebugLog.log("control host: edge switch watching \(portals.count) stretch\(portals.count == 1 ? "" : "es") of edge")
    }

    private func stopEdgeWatcher() { edgeWatcher?.cancel(); edgeWatcher = nil }

    /// The pointer rested on the hand-off edge: take input focus with an invisible full-screen
    /// panel and start window-mode capture. A non-activating panel can take keyboard focus
    /// without KMctrl becoming the active app (which macOS may refuse to a background app);
    /// app activation is the fallback. Logs which path worked, and skips the switch — leaving
    /// the pointer alone — if neither did.
    private func edgeHandoff(entry: CGPoint?, portal: Int?, display: UInt32) {
        guard state == .connected, edgePanel == nil else { hopFailed(); return }
        pendingEntry = entry
        enteredPortal = portal
        let panel = EdgeCapturePanel.make(on: screenUnderPointer(fallback: display))
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = FocusRestore.target(front: front, frontIsRegular: front?.activationPolicy == .regular,
                                          lastRegular: lastRegularApp, me: NSRunningApplication.current)
        edgePanel = panel
        panel.orderFrontRegardless()
        panel.makeKey()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.edgePanel === panel else { return }
            if panel.isKeyWindow { self.beginEdgeCapture(panel, via: "non-activating panel"); return }
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.edgePanel === panel else { return }
                if panel.isKeyWindow { self.beginEdgeCapture(panel, via: "app activation"); return }
                let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
                DebugLog.log("control host: edge switch skipped — macOS did not give KMctrl focus (front: \(front))", .warn)
                self.tearDownEdgePanel(restoreFocus: false)
                self.hopFailed()
            }
        }
    }

    private func beginEdgeCapture(_ panel: EdgeCapturePanel, via path: String) {
        guard state == .connected else { tearDownEdgePanel(restoreFocus: true); hopFailed(); return }
        hopPending = false
        DebugLog.log("control host: edge switch — focus via \(path) (app active: \(NSApp.isActive)) — \(edgeDiagnostics())")
        capturedViaEdge = true
        // If the panel loses focus to another app (e.g. ⌘-Tab), keys would go elsewhere: release.
        // If it lost it to one of our own windows (KMctrl coming to the front), take it back.
        edgePanelResign = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .capturing, self.capturedViaEdge else { return }
                if let k = NSApp.keyWindow, k !== panel {
                    DebugLog.log("control host: edge capture focus moved to a KMctrl window — taking it back")
                    panel.makeKey()
                    return
                }
                DebugLog.log("control host: edge capture lost focus — releasing (front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))", .warn)
                self.endCapture()
            }
        }
        // Put the other Mac's pointer where ours crossed the edge, before any moves.
        if let e = pendingEntry { sendOnQueue(ControlEvent(kind: .enterAt, dx: e.x, dy: e.y)) }
        pendingEntry = nil
        installMonitor()
        enterCapture()
        bringToFrontForPointerLock()
    }

    /// The panel has the keyboard, but macOS applies the pointer lock (and hidden cursor) only
    /// while KMctrl is the frontmost app — with Ice or Code in front the work pointer moved with
    /// the home one. Ask to come to the front; `didBecomeActive` then re-locks.
    private func bringToFrontForPointerLock() {
        guard state == .capturing, !NSRunningApplication.current.isActive else { return }
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        DebugLog.log("control host: bringing KMctrl to the front for the pointer lock (front: \(front))")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.state == .capturing, !NSRunningApplication.current.isActive else { return }
            let now = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            DebugLog.log("control host: macOS kept \(now) in front — the pointer lock may not hold", .warn)
        }
    }

    private func tearDownEdgePanel(restoreFocus: Bool) {
        if let o = edgePanelResign { NotificationCenter.default.removeObserver(o); edgePanelResign = nil }
        edgePanel?.orderOut(nil); edgePanel = nil
        capturedViaEdge = false
        if restoreFocus, NSApp.isActive, let prev = previousApp, prev != NSRunningApplication.current {
            prev.activate(options: [])                  // give focus back to what you were using
        }
        previousApp = nil
    }

    /// The screen the pointer is on — the capture panel must sit under it, or a click would land
    /// on another app (after crossing a seam that is the next monitor, not the one left) —
    /// falling back to `displayID`'s screen.
    private func screenUnderPointer(fallback displayID: UInt32) -> NSScreen {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        func screen(_ id: UInt32) -> NSScreen? {
            NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == id }
        }
        if let p = CGEvent(source: nil)?.location {
            var id: CGDirectDisplayID = 0, count: UInt32 = 0
            if CGGetDisplaysWithPoint(p, 1, &id, &count) == .success, count > 0, let s = screen(id) { return s }
        }
        return screen(displayID) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func waitForActivation(attempts: Int, _ done: @escaping (Bool) -> Void) {
        if NSApp.isActive || attempts == 0 { done(NSApp.isActive); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.waitForActivation(attempts: attempts - 1, done)
        }
    }

    private func enterCapture() {
        guard state == .connected else { return }
        willCapture?()                              // another Mac being driven lets go first
        capturingFlag.value = true
        captureAnchor = CGEvent(source: nil)?.location
        CGDisplayHideCursor(CGMainDisplayID())
        CGAssociateMouseAndMouseCursorPosition(0)   // decouple hardware mouse from cursor
        if !edgeModeEnabled { pinWindowsToAllSpaces(true) }
        state = .capturing
        watchdog.captureBegan(at: Self.nowMs() / 1000)
        startFlushTimer()
        hint.flash()                                // remind how to release
        wakeRemoteDisplay()                         // in case the remote display is asleep
        DebugLog.log("control host: capture begin")
    }

    private func leaveCapture(warpInsideEdge: Bool, hop: Bool = false) {
        capturingFlag.value = false
        state = .connected                          // set first — prevents reentrancy
        lastCaptureEnd = Date()
        hint.hide()
        if !edgeModeEnabled { pinWindowsToAllSpaces(false) }
        flushTimer?.cancel(); flushTimer = nil
        captureAnchor = nil
        CGAssociateMouseAndMouseCursorPosition(1)   // always restore the cursor
        CGDisplayShowCursor(CGMainDisplayID())
        if let landing = returnLanding {            // handed back at the edge: cross at the matching place
            CGWarpMouseCursorPosition(landing)
        } else if warpInsideEdge, let g = handoff, let i = enteredPortal ?? g.anchorPortal, g.portals.indices.contains(i) {
            // Released another way: land in the middle of the stretch it went across, off the edge.
            let rs = g.portals[i].remoteSpan, mid = (rs.lowerBound + rs.upperBound) / 2
            CGWarpMouseCursorPosition(g.returnPoint(portal: i, leaving: CGPoint(x: mid, y: mid)))
        } else if warpInsideEdge {                  // move off the edge so it won't re-trigger
            let b = EdgeCapture.bounds(forDisplay: controlDisplayID)  // the chosen monitor's edge
            let p: CGPoint
            switch controlEdge {
            case .right:  p = CGPoint(x: b.maxX - 60, y: b.midY)
            case .left:   p = CGPoint(x: b.minX + 60, y: b.midY)
            case .top:    p = CGPoint(x: b.midX, y: b.minY + 60)
            case .bottom: p = CGPoint(x: b.midX, y: b.maxY - 60)
            }
            CGWarpMouseCursorPosition(p)
        }
        returnLanding = nil
        enteredPortal = nil
        edge?.release()                              // edge tap: stop swallowing local input
        releaseSentAt = ControlHost.nowMs()          // the clipboard hand-back may follow
        sendOnQueue(ControlEvent(kind: .releaseAll))   // flushes pending move + releaseAll
        if capturedViaEdge { tearDownEdgePanel(restoreFocus: !hop) }
        DebugLog.log("control host: capture end")
    }

    private func startFlushTimer() {
        flushTimer?.cancel()
        let buf = moveBuffer; let box = linkBox; let lag = inputLag
        let intervalMs = Self.flushIntervalMs
        let timer = DispatchSource.makeTimerSource(queue: flushQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(intervalMs), leeway: .nanoseconds(0))
        var sent = 0, ticks = 0
        var window = DispatchTime.now()
        var lastPing = DispatchTime.now()
        // The pointer is locked where capture began; if it moves, macOS dropped the lock. Only
        // watched for edge switches — the path where the lock was seen to fail.
        let watchPointer = capturedViaEdge
        var pointer = PointerLock(anchor: captureAnchor ?? CGEvent(source: nil)?.location ?? .zero)
        var drifted = 0
        timer.setEventHandler { [weak self] in
            guard let link = box.link else { return }
            ticks += 1
            if watchPointer, ticks % 4 == 0, let p = CGEvent(source: nil)?.location {   // ~30 Hz is plenty
                switch pointer.check(p, now: ProcessInfo.processInfo.systemUptime) {
                case .held: break
                case .drifted: drifted += 1
                case .relock:
                    drifted += 1
                    let anchor = pointer.anchor
                    Task { @MainActor in self?.relockPointer(at: anchor) }
                case .gaveUp:
                    drifted += 1
                    Task { @MainActor in
                        guard let self, self.state == .capturing else { return }
                        DebugLog.log("control host: pointer lock isn't holding — stopped putting the pointer back (\(self.edgeDiagnostics()))", .warn)
                    }
                }
            }
            if let move = buf.takeEvent() {
                if link.sendControlEventSync(move) {
                    sent += 1
                } else {
                    DebugLog.log("control host: send of mouseMove failed", .error)
                    Task { @MainActor in self?.sendFailed(on: link) }
                }
            }
            let now = DispatchTime.now()
            // Latency probe: ~5×/sec, host stamps its own clock; client bounces it back.
            if now.uptimeNanoseconds - lastPing.uptimeNanoseconds >= 200_000_000 {
                if !link.sendControlEventSync(ControlEvent(kind: .ping, dx: ControlHost.nowMs())) {
                    DebugLog.log("control host: send of ping failed", .error)
                    Task { @MainActor in self?.sendFailed(on: link) }
                }
                lastPing = now
            }
            if now.uptimeNanoseconds - window.uptimeNanoseconds >= 1_000_000_000 {
                DebugLog.log("control host: \(sent) moves/s sent (\(ticks) timer ticks/s, \(intervalMs)ms), input lag max \(Int(lag.takeMax())) ms\(drifted > 0 ? ", local pointer drifted \(drifted)×" : "")")
                _ = link.sendControlEventSync(ControlEvent(kind: .hostStats, dx: Double(sent), dy: Double(ticks)))
                sent = 0; ticks = 0; drifted = 0; window = now
            }
        }
        timer.resume()
        flushTimer = timer
    }

    /// What decides whether macOS honours the pointer lock during an edge capture: is the
    /// capture panel on the current Space and on screen, which app is in front, and is the
    /// pointer over the panel.
    private func edgeDiagnostics() -> String {
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        guard let panel = edgePanel else { return "no panel, front: \(front)" }
        let overPanel = NSMouseInRect(NSEvent.mouseLocation, panel.frame, false)
        return "KMctrl frontmost: \(NSRunningApplication.current.isActive), panel on active Space: \(panel.isOnActiveSpace), key: \(panel.isKeyWindow), pointer over panel: \(overPanel), front: \(front)"
    }

    /// The local pointer moved while captured — macOS dropped the lock taken in `enterCapture`.
    /// Put it back where capture began and lock it again.
    private func relockPointer(at anchor: CGPoint) {
        guard state == .capturing else { return }
        DebugLog.log("control host: local pointer moved during capture — put back and re-locked", .warn)
        CGWarpMouseCursorPosition(anchor)
        CGAssociateMouseAndMouseCursorPosition(0)
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged,
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .scrollWheel,
            .systemDefined,   // media keys (volume / brightness / playback)
            // Gestures are swallowed while capturing (never forwarded) so a horizontal
            // swipe can't trigger in-app navigation or steal the capture.
            .swipe, .gesture, .magnify, .rotate, .smartMagnify, .pressure
        ]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, self.state == .capturing else { return event }
            // Release hotkey: control + option + command held together.
            if event.type == .flagsChanged {
                let f = event.modifierFlags
                if f.contains(.control), f.contains(.option), f.contains(.command) {
                    DebugLog.log("control host: release chord pressed")
                    self.endCapture(); return nil
                }
            }
            guard let ce = self.translate(event) else {
                // Only consume what we forward: unrelated system-defined events pass through.
                return event.type == .systemDefined ? event : nil
            }
            if ce.kind == .mouseMove {
                self.inputLag.note(eventTime: event.timestamp, now: ProcessInfo.processInfo.systemUptime)
                self.moveBuffer.add(dx: ce.dx, dy: ce.dy, flags: ce.flags)   // coalesced, flushed by timer
            } else {
                self.sendOnQueue(ce)                    // flushes pending move, keeps clicks positioned
            }
            return nil   // consume so the work Mac doesn't also act on it
        }
    }

    private func translate(_ e: NSEvent) -> ControlEvent? {
        let flags = cgFlags(e.modifierFlags)
        switch e.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return ControlEvent(kind: .mouseMove, dx: e.deltaX * mouseSensitivity, dy: e.deltaY * mouseSensitivity, flags: flags)
        case .leftMouseDown:  return ControlEvent(kind: .mouseDown, button: 0, flags: flags)
        case .leftMouseUp:    return ControlEvent(kind: .mouseUp, button: 0, flags: flags)
        case .rightMouseDown: return ControlEvent(kind: .mouseDown, button: 1, flags: flags)
        case .rightMouseUp:   return ControlEvent(kind: .mouseUp, button: 1, flags: flags)
        case .otherMouseDown: return ControlEvent(kind: .mouseDown, button: 2, flags: flags)
        case .otherMouseUp:   return ControlEvent(kind: .mouseUp, button: 2, flags: flags)
        case .scrollWheel:    return ControlEvent(kind: .scroll, scrollX: e.scrollingDeltaX, scrollY: e.scrollingDeltaY, flags: flags)
        case .keyDown:
            var ce = ControlEvent(kind: .keyDown, keyCode: Int(e.keyCode), flags: flags)
            // The typed characters go along, so typing follows this Mac's keyboard layout.
            ce.chars = KeyCharacters.override(for: e.characters, flags: flags)
            return ce
        case .keyUp:          return ControlEvent(kind: .keyUp, keyCode: Int(e.keyCode), flags: flags)
        case .flagsChanged:   return ControlEvent(kind: .flagsChanged, flags: flags)
        case .systemDefined:
            guard e.subtype.rawValue == MediaKey.subtypeAuxControl,
                  let mk = MediaKey.decode(data1: e.data1), MediaKey.forwarded.contains(mk.key)
            else { return nil }
            return ControlEvent(kind: .mediaKey, button: mk.isDown ? 1 : 0, keyCode: mk.key, flags: flags)
        default: return nil   // gestures (.swipe etc.) are swallowed during capture, never forwarded
        }
    }

    // Thread-safe accumulator for coalesced mouse deltas (written on main, drained by the
    // flush timer on its own queue).
    final class MoveBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var dx = 0.0, dy = 0.0, flags: UInt64 = 0, dirty = false
        func add(dx: Double, dy: Double, flags: UInt64) {
            lock.lock(); self.dx += dx; self.dy += dy; self.flags = flags; dirty = true; lock.unlock()
        }
        func take() -> (dx: Double, dy: Double, flags: UInt64)? {
            lock.lock(); defer { lock.unlock() }
            guard dirty else { return nil }
            let r = (dx, dy, flags); dx = 0; dy = 0; dirty = false; return r
        }
        /// Drain the coalesced delta as a ready `.mouseMove` event, or nil if nothing pending.
        func takeEvent() -> ControlEvent? {
            guard let m = take() else { return nil }
            return ControlEvent(kind: .mouseMove, dx: m.dx, dy: m.dy, flags: m.flags)
        }
    }

    /// Holds the active link so off-main capture/timer threads can send without a
    /// main-actor hop.
    final class LinkBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _link: PeerLink?
        var link: PeerLink? {
            get { lock.lock(); defer { lock.unlock() }; return _link }
            set { lock.lock(); _link = newValue; lock.unlock() }
        }
    }

    private func cgFlags(_ mf: NSEvent.ModifierFlags) -> UInt64 {
        var cg: CGEventFlags = []
        if mf.contains(.shift)    { cg.insert(.maskShift) }
        if mf.contains(.control)  { cg.insert(.maskControl) }
        if mf.contains(.option)   { cg.insert(.maskAlternate) }
        if mf.contains(.command)  { cg.insert(.maskCommand) }
        if mf.contains(.capsLock) { cg.insert(.maskAlphaShift) }
        if mf.contains(.function) { cg.insert(.maskSecondaryFn) }
        return cg.rawValue
    }
}

/// A Bool shared with a timer on another queue.
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
