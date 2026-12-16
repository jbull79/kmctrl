import AppKit
import Combine

/// The controlling side when this Mac drives several others: one `ControlHost` session per
/// controlled Mac, by name. Each session is the same one-to-one link as before, so the Macs being
/// controlled need nothing new. Capture is exclusive (starting on one Mac lets go of any other),
/// and where two controlled Macs' screens touch in the arrangement, pushing across that side goes
/// straight from one to the other.
@MainActor
final class ControlHub: ObservableObject {
    /// Every session, oldest first. A Mac you disconnected keeps its (idle) session for next time.
    @Published private(set) var hosts: [ControlHost] = []
    /// The Mac being driven now.
    @Published private(set) var capturing: ControlHost?
    /// Any session open or opening: the re-grab hotkey is live then.
    @Published private(set) var anyActive = false
    /// Any open session has an end on Wi-Fi.
    @Published private(set) var usesWiFi = false

    /// Shared by every session: no edge watcher switches while any Mac is being driven.
    private let capturingFlag = LockedFlag()
    private var names: [ObjectIdentifier: String] = [:]
    private var tiles: [ObjectIdentifier: CGRect] = [:]
    private var watchers: [ObjectIdentifier: AnyCancellable] = [:]
    private var pathWatchers: [ObjectIdentifier: AnyCancellable] = [:]
    private weak var lastCaptured: ControlHost?

    // Shared settings and hooks, applied to every session.
    var mouseSensitivity = 1.0 { didSet { hosts.forEach { $0.mouseSensitivity = mouseSensitivity } } }
    var mainWindowProvider: () -> NSWindow? = { nil }
    var hostCheck: (_ name: String, _ fingerprint: String) -> HostPins.Check = { _, _ in .firstUse }
    var onClipboardReceived: (ClipboardPayload, String) -> Void = { _, _ in }
    /// Sets a session up before it connects: switch modes and that Mac's place in the arrangement.
    var configure: (ControlHost, String) -> Void = { _, _ in }
    /// A session changed state (session, old, new, its Mac's fingerprint), after the change.
    var onStateChange: ((ControlHost, ControlHost.State, ControlHost.State, String?) -> Void)?
    /// Makes a session; tests replace it.
    var makeHost: (LockedFlag) -> ControlHost = { ControlHost(capturing: $0) }

    func name(of host: ControlHost) -> String { names[ObjectIdentifier(host)] ?? host.peerName ?? "the other Mac" }
    func host(named name: String) -> ControlHost? { hosts.first { names[ObjectIdentifier($0)] == name } }
    /// Sessions open or opening, oldest first.
    var active: [ControlHost] { hosts.filter { $0.state != .idle } }

    // MARK: Sessions

    func connect(to peer: Peer, localName: String) {
        let h = host(named: peer.name) ?? add(peer.name)
        guard h.state == .idle else { return }
        configure(h, peer.name)
        h.connect(to: peer, localName: localName)
    }

    func disconnect(_ name: String) { host(named: name)?.disconnect() }
    func disconnectAll() { hosts.forEach { $0.disconnect() } }

    private func add(_ name: String) -> ControlHost {
        let h = makeHost(capturingFlag)
        let id = ObjectIdentifier(h)
        names[id] = name
        h.mouseSensitivity = mouseSensitivity
        h.mainWindowProvider = { [weak self] in self?.mainWindowProvider() }
        h.hostCheck = { [weak self] n, fp in self?.hostCheck(n, fp) ?? .firstUse }
        h.onClipboardReceived = { [weak self] p, fp in self?.onClipboardReceived(p, fp) }
        h.neighbours = { [weak self, weak h] in h.map { self?.neighbours(of: $0) ?? [] } ?? [] }
        h.canHop = { [weak self] to in self?.host(named: to)?.state == .connected }
        h.onHop = { [weak self] to, entry in self?.hop(to: to, entry: entry) }
        h.willCapture = { [weak self, weak h] in if let h { self?.releaseOthers(than: h) } }
        h.onLayout = { [weak self, weak h] in if let h { self?.laidOut(h) } }
        var previous = h.state
        // @Published sends before the value changes: act once it has.
        watchers[id] = h.$state.removeDuplicates().dropFirst().sink { [weak self, weak h] state in
            let old = previous; previous = state
            let fingerprint = h?.peerFingerprint     // a session that ends clears it right after
            Task { @MainActor in
                guard let self, let h else { return }
                self.stateChanged(h, from: old, to: state, fingerprint: fingerprint)
            }
        }
        pathWatchers[id] = h.$path.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let onWiFi = self.hosts.contains { $0.path?.usesWiFi == true }
                if self.usesWiFi != onWiFi { self.usesWiFi = onWiFi }
            }
        }
        hosts.append(h)
        return h
    }

    private func stateChanged(_ h: ControlHost, from old: ControlHost.State, to new: ControlHost.State, fingerprint: String?) {
        if new == .capturing { capturing = h; lastCaptured = h } else if capturing === h { capturing = nil }
        anyActive = hosts.contains { $0.state != .idle }
        if new == .idle { tiles[ObjectIdentifier(h)] = nil }
        // A Mac connecting or going away changes the ways straight across between the others.
        if (old == .connecting && new == .connected) || new == .idle { notifyOthers(than: h) }
        onStateChange?(h, old, new, fingerprint)
        objectWillChange.send()
    }

    // MARK: Capture across several Macs

    private func releaseOthers(than h: ControlHost) {
        for o in hosts where o !== h && o.state == .capturing { o.endCapture() }
    }

    /// The Mac being driven was pushed through the side that touches `to`: drive that one now.
    private func hop(to name: String, entry: CGPoint) {
        guard let next = host(named: name), next.state == .connected else {
            DebugLog.log("control hub: \(name) isn't connected — can't go straight on to it", .warn)
            capturingFlag.value = false
            return
        }
        capturingFlag.value = true      // no edge watcher fires in the moment between the two
        next.hopIn(entry: entry)
    }

    /// The re-grab hotkey: while driving a Mac it releases; otherwise it takes up the Mac driven
    /// last, else the first connected one.
    func regrab() {
        if let c = capturing { c.regrab(); return }
        let ready = hosts.filter { $0.state == .connected }
        (ready.first { $0 === lastCaptured } ?? ready.first)?.regrab()
    }

    // MARK: Arrangement

    private func neighbours(of h: ControlHost) -> [HandoffNeighbour] {
        hosts.compactMap { o in
            guard o !== h, o.state == .connected || o.state == .capturing, let t = o.currentTile else { return nil }
            return HandoffNeighbour(name: name(of: o), tile: t, screen: o.currentRemoteScreen ?? .assumedRemote)
        }
    }

    /// A session laid its screen out again: if it moved, the others' ways across change.
    private func laidOut(_ h: ControlHost) {
        let id = ObjectIdentifier(h), t = h.currentTile
        guard tiles[id] != t else { return }
        tiles[id] = t
        notifyOthers(than: h)
    }

    private func notifyOthers(than h: ControlHost) {
        for o in hosts where o !== h { o.neighboursChanged() }
    }

    /// Settings changed where the Macs sit: each open session takes its own place at once.
    func placementsChanged(_ placements: [String: PeerPlacement]) {
        for h in hosts {
            guard let p = placements[name(of: h)] else { continue }
            h.remoteScreenFallback = p.remoteScreen ?? h.remoteScreenFallback
            h.arrangementChanged(edge: p.edge, displayID: p.displayID, identity: p.identity, offsetMM: p.offsetMM)
        }
    }

    // MARK: Side channels

    func wakeAll() { active.forEach { $0.wakeRemoteDisplay() } }

    /// Asks every open session for its Mac's log; the names asked.
    func requestPeerLogs() -> [String] { hosts.filter { $0.requestPeerLog() }.map { name(of: $0) } }

    func sendClipboard(_ payload: ClipboardPayload, to fingerprint: String) throws {
        guard let h = hosts.first(where: { $0.peerFingerprint == fingerprint }) else { throw LinkError.closed }
        try h.sendClipboard(payload)
    }
}

/// Sessions are listed by identity.
extension ControlHost: Identifiable {}
