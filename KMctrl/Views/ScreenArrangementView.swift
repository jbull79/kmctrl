import SwiftUI
import AppKit

/// Visual hand-off arrangement: this Mac's real monitor layout plus each controlled Mac's screen,
/// drawn to physical size (mm) at the monitor it sits beside, so a 24" beside a 49" looks — and
/// maps — the way the desk does. Drop each Mac next to the **specific monitor** and edge it sits
/// beside (or on the seam between two monitors), then slide it along that edge to where it really
/// is. Every monitor edge next to the chosen Mac is highlighted: each one hands off. Two Macs'
/// screens can't cover each other; dropped side by side (or close), they snap flush and the
/// pointer goes straight from one to the other.
struct ScreenArrangementView: View {
    /// Each Mac's place, by name. "" is the one Mac placed before Macs were named here.
    @Binding var placements: [String: PeerPlacement]

    @State private var dragName: String?
    @State private var drag: PeerPlacement?
    @State private var selected: String?
    @State private var refusal: String?

    var body: some View {
        let monitors = Self.monitors()
        let names = placements.keys.sorted()
        let focus = dragName ?? selected.flatMap { placements[$0] == nil ? nil : $0 } ?? names.first
        let live = Dictionary(uniqueKeysWithValues: names.compactMap { n -> (String, PeerPlacement)? in
            ((n == dragName ? drag : nil) ?? placements[n]).map { (n, $0) }
        })
        let tiles = live.compactMapValues { $0.tile(among: monitors) }
        let layout = focus.flatMap { f in live[f].map { Self.layout(f, $0, monitors: monitors, live: live, tiles: tiles) } }
        let blocked = dragName.flatMap { n in drag.map { d in
            PeerPlacement.snapped(d, monitors: monitors, others: names.filter { $0 != n }.compactMap { tiles[$0] }) == nil
        } } ?? false
        let missing = focus.flatMap { live[$0] }.map { p in
            dragName == nil && p.identity != nil
                && HandoffAnchor.resolve(saved: p.identity, savedID: p.displayID, among: monitors) == nil
        } ?? false
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let c = canvas(layout, focus: focus, live: live, tiles: tiles, monitors: monitors, in: geo.size)
                ZStack {
                    ArrangementDrawing(canvas: c, tileLabel: focus.map { tileLabel($0, live[$0]) } ?? "",
                                       tileIcon: "desktopcomputer", tileTint: blocked ? .red : .accentColor)
                    // The chosen Mac last, so it's on top.
                    ForEach(names.filter { $0 != focus } + (focus.map { [$0] } ?? []), id: \.self) { n in
                        if let r = n == focus ? c.tile : c.others.first(where: { $0.id == n })?.rect {
                            handle(n, rect: r, canvas: c, monitors: monitors)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .frame(height: 170)
            if let refusal {
                Text(refusal).font(.caption).foregroundStyle(.red)
            }
            if missing, let f = focus, let p = live[f] {
                Text("\(p.identity?.name.isEmpty == false ? p.identity!.name : "The monitor you placed \(title(f)) beside") isn’t connected, so \(title(f)) is shown beside the main display for now. Your arrangement is kept and comes back with the monitor.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let layout, let f = focus {
                Text(caption(layout, name: f))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    /// Drag (and click to choose) one Mac's screen.
    private func handle(_ n: String, rect r: CGRect, canvas c: ArrangementCanvas, monitors: [HandoffMonitor]) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .frame(width: r.width, height: r.height)
            .position(x: r.midX, y: r.midY)
            .onTapGesture { selected = n }
            .gesture(
                DragGesture(coordinateSpace: .local)
                    .onChanged { v in
                        guard let p = placements[n], let hit = nearest(to: v.location, in: c.monitors) else { return }
                        let e = edgeOf(point: v.location, rect: hit.rect)
                        let remote = p.remoteScreen ?? .assumedRemote
                        dragName = n; selected = n; refusal = nil
                        drag = PeerPlacement(edge: e, displayID: hit.id,
                                             identity: monitors.first { $0.id == hit.id }?.identity,
                                             offsetMM: offset(draggedTo: v.location, beside: hit, edge: e, scale: c.scale, other: remote),
                                             remoteScreen: p.remoteScreen)
                    }
                    .onEnded { _ in
                        defer { dragName = nil; drag = nil }
                        guard let d = drag else { return }
                        let others = placements.filter { $0.key != n }.compactMap { $0.value.tile(among: monitors) }
                        if let fitted = PeerPlacement.snapped(d, monitors: monitors, others: others) {
                            placements[n] = fitted
                        } else {
                            refusal = "No room there without covering another Mac’s screen — \(title(n)) stays where it was."
                        }
                    }
            )
            .contextMenu {
                if !n.isEmpty {
                    Button("Forget where \(n) sits") { placements[n] = nil; if selected == n { selected = nil } }
                }
            }
    }

    // MARK: Model

    /// This Mac's monitors, in NSScreen order (labels match "Screen 1, 2…" there).
    static func monitors() -> [HandoffMonitor] {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.compactMap { s in
            guard let id = (s.deviceDescription[key] as? NSNumber)?.uint32Value else { return nil }
            return HandoffMonitor(id: id, screen: .display(id), name: s.localizedName,
                                  identity: .of(id, name: s.localizedName))
        }
    }

    private static func layout(_ name: String, _ p: PeerPlacement, monitors: [HandoffMonitor],
                               live: [String: PeerPlacement], tiles: [String: CGRect]) -> HandoffLayout {
        let neighbours = tiles.filter { $0.key != name }.sorted { $0.key < $1.key }.map { n, t in
            HandoffNeighbour(name: n, tile: t, screen: live[n]?.remoteScreen ?? .assumedRemote)
        }
        return HandoffLayout(monitors: monitors, remote: p.remoteScreen ?? .assumedRemote, anchorID: p.anchor(among: monitors),
                             edge: p.edge, offsetMM: p.offsetMM, neighbours: neighbours)
    }

    private static func inches(_ g: ScreenGeometry) -> Int {
        let d = (hypot(g.widthMM, g.heightMM) / 25.4).rounded()
        return d.isFinite && d >= 0 && d < 10_000 ? Int(d) : 0   // never trap on a bad size
    }

    private func title(_ name: String) -> String { name.isEmpty ? "the other Mac" : name }

    private func tileLabel(_ name: String, _ p: PeerPlacement?) -> String {
        let size = p?.remoteScreen.map { "\(Self.inches($0))″" } ?? "\(Self.inches(.assumedRemote))″?"
        return name.isEmpty ? size : "\(name) · \(size)"
    }

    private func label(_ i: Int, _ m: HandoffMonitor, count: Int) -> String {
        count == 1 ? "This Mac" : (m.name.isEmpty ? "Screen \(i + 1)" : m.name)
    }

    private func caption(_ layout: HandoffLayout, name: String) -> String {
        let who = title(name)
        guard !layout.portals.isEmpty else {
            return "\(who.prefix(1).uppercased() + who.dropFirst()) doesn't touch any edge here — drag it next to a monitor."
        }
        let names = Dictionary(layout.monitors.enumerated().map { ($1.id, label($0, $1, count: layout.monitors.count)) },
                               uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        let ways = layout.portals.compactMap { p -> String? in
            let s = "\(names[p.displayID] ?? "a screen")’s \(p.edge.label.lowercased()) edge"
            return seen.insert(s).inserted ? s : nil
        }
        let between = layout.isBetweenMonitors ? " It sits between two screens: crossing that seam switches." : ""
        let hops = Array(Set(layout.hops.map(\.neighbour))).sorted().map(title)
        let across = hops.isEmpty ? "" : " Its side touching \(hops.joined(separator: " and ")) goes straight across."
        return "Move off the highlighted edge\(ways.count == 1 ? "" : "s") (\(ways.joined(separator: ", "))) to take control of \(who); ⌃⌥⌘ releases.\(between)\(across)"
    }

    private func canvas(_ layout: HandoffLayout?, focus: String?, live: [String: PeerPlacement], tiles: [String: CGRect],
                        monitors: [HandoffMonitor], in size: CGSize) -> ArrangementCanvas {
        // Pad the monitors by the largest tile's size on every side, so the canvas doesn't
        // rescale (and jump under the cursor) as a tile is dragged around.
        let union = monitors.reduce(CGRect.null) { $0.union($1.screen.rect) }
        let k = monitors.map { max(HandoffLayout.pointsPerMM($0.screen, along: .top),
                                   HandoffLayout.pointsPerMM($0.screen, along: .left)) }.max() ?? 1
        let biggest = (live.values.map { $0.remoteScreen ?? .assumedRemote } + [.assumedRemote])
            .map { max($0.widthMM, $0.heightMM) }.max() ?? 0
        let pad = biggest * k + 60
        let anchor = layout?.anchorID
        return ArrangementCanvas(
            size: size, world: union.isNull ? .zero : union.insetBy(dx: -pad, dy: -pad),
            monitors: monitors.enumerated().map { i, m in
                .init(id: m.id, screen: m.screen, label: label(i, m, count: monitors.count), highlighted: m.id == anchor)
            },
            tile: layout.flatMap { $0.displaysAsleep ? nil : $0.tile },
            links: layout.map { l in l.portals.compactMap { p in
                l.monitors.firstIndex { $0.id == p.displayID }.map { .init(monitor: $0, edge: p.edge, span: p.span) }
            } } ?? [],
            insertedToward: layout.flatMap { $0.isBetweenMonitors ? $0.edge : nil },
            others: tiles.filter { $0.key != focus }.sorted { $0.key < $1.key }.map { n, t in
                .init(id: n, rect: t, label: tileLabel(n, live[n]))
            },
            hops: layout?.hops.map { .init(side: $0.side, span: $0.span) } ?? [])
    }

    /// Offset (mm along the edge) for the tile centred on the drag location, kept so at least a
    /// fifth of it still touches the monitor.
    private func offset(draggedTo p: CGPoint, beside m: ArrangementCanvas.Monitor, edge: ScreenEdge, scale: Double,
                        other: ScreenGeometry) -> Double {
        let along = HandoffLayout.alongIsX(edge)
        let pxPerMM = HandoffLayout.pointsPerMM(m.screen, along: edge) * scale
        let lenMM = along ? other.widthMM : other.heightMM
        let monitorMM = along ? m.screen.widthMM : m.screen.heightMM
        let start = along ? m.rect.minX : m.rect.minY
        let raw = ((along ? p.x : p.y) - lenMM * pxPerMM / 2 - start) / pxPerMM
        return min(max(raw, -lenMM * 0.8), monitorMM - lenMM * 0.2)
    }

    /// Monitor whose rect is nearest the point (by clamped distance).
    private func nearest(to p: CGPoint, in monitors: [ArrangementCanvas.Monitor]) -> ArrangementCanvas.Monitor? {
        monitors.min { dist(p, $0.rect) < dist(p, $1.rect) }
    }
    private func dist(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let cx = min(max(p.x, r.minX), r.maxX), cy = min(max(p.y, r.minY), r.maxY)
        return hypot(p.x - cx, p.y - cy)
    }

    /// Which edge of `rect` the point is closest to.
    private func edgeOf(point p: CGPoint, rect r: CGRect) -> ScreenEdge {
        let d: [(ScreenEdge, CGFloat)] = [
            (.left, abs(p.x - r.minX)), (.right, abs(p.x - r.maxX)),
            (.top, abs(p.y - r.minY)), (.bottom, abs(p.y - r.maxY)),
        ]
        return d.min { $0.1 < $1.1 }!.0
    }
}

/// Monitors, the other Mac's screen and the edges between them, fitted to a canvas. Global points
/// are y-down, like the canvas.
struct ArrangementCanvas {
    struct Monitor: Identifiable {
        let id: UInt32
        let screen: ScreenGeometry          // global points + physical size
        var rect: CGRect = .zero            // on the canvas, where it really is (for dragging)
        var drawn: CGRect = .zero           // on the canvas, moved aside for an inserted tile
        let label: String
        let highlighted: Bool

        init(id: UInt32, screen: ScreenGeometry, label: String, highlighted: Bool) {
            self.id = id; self.screen = screen; self.label = label; self.highlighted = highlighted
        }
    }
    /// A stretch of monitor `monitor`'s edge that hands off, in global points.
    struct Link {
        let monitor: Int
        let edge: ScreenEdge
        let span: ClosedRange<Double>
    }
    /// Another controlled Mac's screen (global points in, canvas out).
    struct Other: Identifiable {
        let id: String
        var rect: CGRect
        let label: String
    }
    /// A stretch of the tile's side that goes straight on to another Mac, in global points.
    struct Hop {
        let side: ScreenEdge
        let span: ClosedRange<Double>
    }

    private(set) var monitors: [Monitor]
    private(set) var tile: CGRect?
    private(set) var others: [Other] = []
    /// Each link as a segment on the canvas.
    private(set) var segments: [(CGPoint, CGPoint)] = []
    let scale: Double

    /// `world` (global points) is what fits the canvas; nil → the monitors and tile, padded.
    /// `insertedToward`: the tile sits on a seam between monitors, pushing those beyond it this
    /// way — drawn moved aside so it shows in the gap (dragging still uses the real places).
    init(size: CGSize, world: CGRect?, monitors: [Monitor], tile: CGRect?, links: [Link], insertedToward: ScreenEdge? = nil,
         others: [Other] = [], hops: [Hop] = []) {
        let real = monitors.map { $0.screen.rect }
        let placed = tile.flatMap { t in insertedToward.map { Self.spread(real, around: t, toward: $0) } } ?? real
        let fit: CGRect = world ?? {
            let u = (placed + others.map(\.rect)).reduce(tile ?? .null) { $0.union($1) }
            let pad = max(u.width, u.height) * 0.04
            return u.isNull ? .zero : u.insetBy(dx: -pad, dy: -pad)
        }()
        let w = fit.width > 0 && fit.height > 0 ? fit : CGRect(x: 0, y: 0, width: 1, height: 1)
        let scale = min(size.width / w.width, size.height / w.height)
        let ox = (size.width - w.width * scale) / 2, oy = (size.height - w.height * scale) / 2
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: (x - w.minX) * scale + ox, y: (y - w.minY) * scale + oy)
        }
        func map(_ r: CGRect) -> CGRect {
            let o = point(r.minX, r.minY)
            return CGRect(x: o.x, y: o.y, width: r.width * scale, height: r.height * scale)
        }
        self.scale = scale
        self.monitors = monitors.enumerated().map { i, m in
            var m = m; m.rect = map(real[i]); m.drawn = map(placed[i]); return m
        }
        self.tile = tile.map(map)
        self.others = others.map { var o = $0; o.rect = map(o.rect); return o }
        segments = links.compactMap { l in
            guard placed.indices.contains(l.monitor) else { return nil }
            let d = placed[l.monitor], s = Self.shifted(l.span, by: l.edge, real[l.monitor], placed[l.monitor])
            switch l.edge {
            case .top:    return (point(s.lowerBound, d.minY), point(s.upperBound, d.minY))
            case .bottom: return (point(s.lowerBound, d.maxY), point(s.upperBound, d.maxY))
            case .left:   return (point(d.minX, s.lowerBound), point(d.minX, s.upperBound))
            case .right:  return (point(d.maxX, s.lowerBound), point(d.maxX, s.upperBound))
            }
        }
        if let t = tile {
            segments += hops.map { h in
                switch h.side {
                case .top:    return (point(h.span.lowerBound, t.minY), point(h.span.upperBound, t.minY))
                case .bottom: return (point(h.span.lowerBound, t.maxY), point(h.span.upperBound, t.maxY))
                case .left:   return (point(t.minX, h.span.lowerBound), point(t.minX, h.span.upperBound))
                case .right:  return (point(t.maxX, h.span.lowerBound), point(t.maxX, h.span.upperBound))
                }
            }
        }
    }

    /// A stretch along a monitor's edge, following the monitor where it was moved aside.
    private static func shifted(_ s: ClosedRange<Double>, by edge: ScreenEdge, _ from: CGRect, _ to: CGRect) -> ClosedRange<Double> {
        let d = HandoffLayout.alongIsX(edge) ? to.minX - from.minX : to.minY - from.minY
        return (s.lowerBound + d)...(s.upperBound + d)
    }

    /// Move the monitors the tile overlaps — and every monitor beyond them — `toward` far enough
    /// to clear it.
    static func spread(_ rects: [CGRect], around t: CGRect, toward e: ScreenEdge) -> [CGRect] {
        let hit = rects.filter { let i = $0.intersection(t); return !i.isNull && i.width > 1 && i.height > 1 }
        guard !hit.isEmpty else { return rects }
        let touch = HandoffLayout.touch
        switch e {
        case .right:
            let from = hit.map(\.minX).min()!, by = hit.map { t.maxX - $0.minX }.max()!
            return rects.map { $0.minX >= from - touch ? $0.offsetBy(dx: by, dy: 0) : $0 }
        case .left:
            let upTo = hit.map(\.maxX).max()!, by = hit.map { $0.maxX - t.minX }.max()!
            return rects.map { $0.maxX <= upTo + touch ? $0.offsetBy(dx: -by, dy: 0) : $0 }
        case .bottom:
            let from = hit.map(\.minY).min()!, by = hit.map { t.maxY - $0.minY }.max()!
            return rects.map { $0.minY >= from - touch ? $0.offsetBy(dx: 0, dy: by) : $0 }
        case .top:
            let upTo = hit.map(\.maxY).max()!, by = hit.map { $0.maxY - t.minY }.max()!
            return rects.map { $0.maxY <= upTo + touch ? $0.offsetBy(dx: 0, dy: -by) : $0 }
        }
    }
}

/// Draws an `ArrangementCanvas`: monitors, the other screen (inset a little so a flush tile still
/// reads as its own screen) and the edges that hand off.
struct ArrangementDrawing: View {
    let canvas: ArrangementCanvas
    let tileLabel: String
    let tileIcon: String
    var tileTint: Color = .accentColor

    var body: some View {
        ZStack {
            ForEach(canvas.monitors) { m in
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Theme.cardFill)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(m.highlighted ? Color.accentColor : Theme.hairline,
                                      lineWidth: m.highlighted ? 2 : 1))
                    .overlay(Text(m.label).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.5).padding(.horizontal, 3))
                    .frame(width: m.drawn.width, height: m.drawn.height)
                    .position(x: m.drawn.midX, y: m.drawn.midY)
            }
            // The other controlled Macs, quieter than the one this picture is about.
            ForEach(canvas.others) { o in
                let r = o.rect.insetBy(dx: min(3, o.rect.width / 4), dy: min(3, o.rect.height / 4))
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(0.35))
                    .overlay(Text(o.label).font(.caption2).lineLimit(1).minimumScaleFactor(0.5)
                        .foregroundStyle(.primary).padding(.horizontal, 3))
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }
            if let t = canvas.tile {
                let r = t.insetBy(dx: min(3, t.width / 4), dy: min(3, t.height / 4))
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tileTint.opacity(0.85))
                    .overlay(VStack(spacing: 1) {
                        Image(systemName: tileIcon)
                        Text(tileLabel).font(.caption2).lineLimit(1).minimumScaleFactor(0.5)
                    }.foregroundStyle(.white))
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .shadow(radius: 2)
            }
            Path { path in
                for (a, b) in canvas.segments { path.move(to: a); path.addLine(to: b) }
            }
            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }
    }
}
