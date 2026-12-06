import CoreGraphics
import Foundation

/// Where one controlled Mac's screen sits among this Mac's monitors: beside which monitor and
/// edge, how far along it (mm, nil = centred), and that Mac's screen as it last reported it.
/// One per Mac, so several can be placed at once.
struct PeerPlacement: Codable, Equatable {
    var edge: ScreenEdge
    var displayID: UInt32
    var identity: DisplayIdentity?
    var offsetMM: Double?
    var remoteScreen: ScreenGeometry?

    /// The monitor it was placed beside, wherever macOS has numbered it now; else the first.
    func anchor(among monitors: [HandoffMonitor]) -> UInt32 {
        if let id = HandoffAnchor.resolve(saved: identity, savedID: displayID, among: monitors) { return id }
        if identity == nil, monitors.contains(where: { $0.id == displayID }) { return displayID }
        return monitors.first?.id ?? 0
    }

    /// Its screen in this Mac's global points; nil with no monitors (displays asleep).
    func tile(among monitors: [HandoffMonitor]) -> CGRect? {
        let l = HandoffLayout(monitors: monitors, remote: remoteScreen ?? .assumedRemote,
                              anchorID: anchor(among: monitors), edge: edge, offsetMM: offsetMM)
        return l.displaysAsleep ? nil : l.tile
    }

    /// `p` slid along its edge so its screen overlaps none of `others`, and, if it ends up within
    /// `snapMM` of one, flush against it so the two touch and the pointer can go straight
    /// across. nil when there's no room there without overlapping.
    static func snapped(_ p: PeerPlacement, monitors: [HandoffMonitor], others: [CGRect],
                        snapMM: Double = 15) -> PeerPlacement? {
        let anchorID = p.anchor(among: monitors)
        guard let anchor = monitors.first(where: { $0.id == anchorID }), var t = p.tile(among: monitors) else { return p }
        let alongX = HandoffLayout.alongIsX(p.edge)
        let k = HandoffLayout.pointsPerMM(anchor.screen, along: p.edge)
        func along(_ r: CGRect) -> ClosedRange<Double> { HandoffLayout.extent(r, alongX: alongX) }
        func across(_ r: CGRect) -> ClosedRange<Double> { HandoffLayout.extent(r, alongX: !alongX) }
        var out = p
        out.offsetMM = p.offsetMM ?? HandoffLayout.centredOffsetMM(local: anchor.screen, remote: p.remoteScreen ?? .assumedRemote,
                                                                   edge: p.edge)
        func shift(_ points: Double) -> Bool {
            out.offsetMM = (out.offsetMM ?? 0) + points / k
            guard let moved = out.tile(among: monitors) else { return false }
            t = moved
            return true
        }
        var moved = false
        for _ in 0..<4 {
            guard let o = others.first(where: { HandoffLayout.overlaps($0, t) }) else { break }
            // Out the nearer way.
            let back = along(o).lowerBound - along(t).upperBound, on = along(o).upperBound - along(t).lowerBound
            guard shift(abs(back) <= abs(on) ? back : on) else { return nil }
            moved = true
        }
        if others.contains(where: { HandoffLayout.overlaps($0, t) }) { return nil }
        if !moved {
            // Close a small gap so the two touch.
            let gaps = others.filter { HandoffLayout.overlap(across($0), across(t)) != nil }.map { o -> Double in
                along(o).lowerBound >= along(t).upperBound - HandoffLayout.touch
                    ? along(o).lowerBound - along(t).upperBound : along(o).upperBound - along(t).lowerBound
            }.filter { abs($0) > HandoffLayout.touch && abs($0) <= snapMM * k }
            if let g = gaps.min(by: { abs($0) < abs($1) }), shift(g),
               others.contains(where: { HandoffLayout.overlaps($0, t) }) { return nil }
        }
        return out
    }

    /// A place for a Mac that hasn't got one: `preferred` if it overlaps none of the `taken`
    /// screens, else the first monitor edge (centred) that overlaps neither them nor a monitor.
    static func free(monitors: [HandoffMonitor], remote: ScreenGeometry?, taken: [CGRect],
                     preferred: PeerPlacement?) -> PeerPlacement {
        func clear(_ p: PeerPlacement, ofMonitors: Bool) -> Bool {
            guard let t = p.tile(among: monitors) else { return false }
            if taken.contains(where: { HandoffLayout.overlaps($0, t) }) { return false }
            return !ofMonitors || !monitors.contains { HandoffLayout.overlaps($0.screen.rect, t) }
        }
        if var p = preferred {
            p.remoteScreen = p.remoteScreen ?? remote
            if clear(p, ofMonitors: false) { return p }
        }
        for m in monitors {
            for e in [ScreenEdge.right, .left, .top, .bottom] {
                let p = PeerPlacement(edge: e, displayID: m.id, identity: m.identity, offsetMM: nil, remoteScreen: remote)
                if clear(p, ofMonitors: true) { return p }
            }
        }
        return preferred ?? PeerPlacement(edge: .right, displayID: monitors.first?.id ?? 0, identity: monitors.first?.identity,
                                          offsetMM: nil, remoteScreen: remote)
    }
}
