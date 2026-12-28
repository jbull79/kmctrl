import Foundation
import CoreGraphics

// Remote windows: one app window from the Mac that runs it (the source) shown on another Mac
// (the viewer). See docs/superpowers/specs/2026-11-10-remote-windows-design.md.
//
// A window session is its own connection (`SessionKind.window`). After the handshake and the
// hello, every sealed frame starts with one byte that says what it is: JSON (`WindowMessage`)
// or an encoded video frame (`VideoFrameHeader` + H.264 in AVCC form).

enum WindowWire {
    /// Version of the window session. The source echoes its own in `WindowMessage.version`.
    static let version = 1
    static let json: UInt8 = 1
    static let video: UInt8 = 2

    static func tagged(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag]); out.append(body); return out
    }
}

/// One window the source offers. Titles can be sensitive, so the list is only ever sent on an
/// authenticated, sealed link to a trusted Mac.
struct SharedWindow: Codable, Equatable, Identifiable {
    var id: UInt32
    var app: String
    var bundleID: String?
    var title: String
    /// Size in points on the source.
    var width: Double
    var height: Double

    var label: String { title.isEmpty || title == app ? app : "\(app) — \(title)" }
}

/// Everything on a window link that isn't video, in either direction.
struct WindowMessage: Codable, Equatable {
    enum Kind: String, Codable {
        case windows     // source → viewer, first reply: accepted or not, and the windows on offer
        case pick        // viewer → source: share this window
        case input       // viewer → source: mouse or keyboard inside the window
        case keyframe    // viewer → source: send a whole picture now
        case cursor      // source → viewer: the pointer's shape changed
        case ping        // viewer → source: `time` is echoed back in a pong
        case pong
        case ended       // either way: the window is gone, or sharing stopped; `reason` says why
    }
    var kind: Kind
    var version: Int? = nil
    var accepted: Bool? = nil
    var reason: String? = nil
    var windows: [SharedWindow]? = nil
    var windowID: UInt32? = nil
    var input: WindowInput? = nil
    var cursor: String? = nil
    var time: Double? = nil
}

/// Mouse or keyboard input inside a shared window. Positions are fractions of the window's
/// content (0…1, top-left origin), so they stay right whatever size either Mac shows it at.
struct WindowInput: Codable, Equatable {
    enum Kind: String, Codable { case move, down, up, drag, scroll, keyDown, keyUp, flags }
    var kind: Kind
    var x: Double = 0
    var y: Double = 0
    var button: Int = 0          // 0 left, 1 right, 2 other
    var clicks: Int = 1
    var scrollX: Double = 0
    var scrollY: Double = 0
    var precise: Bool = false    // trackpad (pixels) rather than a wheel (lines)
    var keyCode: Int = 0
    var flags: UInt64 = 0
    var chars: String? = nil

    /// Values a hostile or broken viewer could send that would make injection misbehave are
    /// clamped or refused here, before anything reaches CGEvent.
    func sanitized() -> WindowInput? {
        guard x.isFinite, y.isFinite, scrollX.isFinite, scrollY.isFinite else { return nil }
        var i = self
        i.x = min(max(x, 0), 1)
        i.y = min(max(y, 0), 1)
        i.button = min(max(button, 0), 2)
        i.clicks = min(max(clicks, 1), 3)
        i.scrollX = min(max(scrollX, -10_000), 10_000)
        i.scrollY = min(max(scrollY, -10_000), 10_000)
        guard (0...0x7F).contains(keyCode) else { return nil }
        if let c = chars, c.utf16.count > 16 { i.chars = String(c.prefix(16)) }
        return i
    }
}

/// Where a point in the shared window lands on the source's screens.
enum WindowGeometry {
    /// `bounds` is the window's frame in global display coordinates (top-left origin, points).
    static func sourcePoint(x: Double, y: Double, in bounds: CGRect) -> CGPoint {
        let fx = min(max(x, 0), 1), fy = min(max(y, 0), 1)
        // Keep the point inside the window: a fraction of 1 is the pixel just past its edge.
        let px = bounds.minX + min(fx * bounds.width, max(bounds.width - 0.5, 0))
        let py = bounds.minY + min(fy * bounds.height, max(bounds.height - 0.5, 0))
        return CGPoint(x: px, y: py)
    }

    /// The part of a view of `viewSize` that shows a picture of `pictureSize`, kept whole and
    /// centred (letterboxed). Input outside it is ignored.
    static func fittedRect(picture pictureSize: CGSize, in viewSize: CGSize) -> CGRect {
        guard pictureSize.width > 0, pictureSize.height > 0, viewSize.width > 0, viewSize.height > 0 else {
            return CGRect(origin: .zero, size: viewSize)
        }
        let scale = min(viewSize.width / pictureSize.width, viewSize.height / pictureSize.height)
        let w = pictureSize.width * scale, h = pictureSize.height * scale
        return CGRect(x: (viewSize.width - w) / 2, y: (viewSize.height - h) / 2, width: w, height: h)
    }

    /// A view point (top-left origin) as fractions of the picture, or nil outside it.
    static func fraction(of point: CGPoint, picture: CGSize, view: CGSize) -> (x: Double, y: Double)? {
        let r = fittedRect(picture: picture, in: view)
        guard r.width > 0, r.height > 0, r.insetBy(dx: -0.5, dy: -0.5).contains(point) else { return nil }
        return (min(max((point.x - r.minX) / r.width, 0), 1), min(max((point.y - r.minY) / r.height, 0), 1))
    }

    /// The pixel size to capture a window at: its own size, scaled down evenly if H.264 can't
    /// take it (4096 a side, about 4K worth of pixels), and rounded to even numbers.
    static func capturePixels(points: CGSize, scale: Double) -> (width: Int, height: Int) {
        var w = max(Double(points.width) * scale, 2), h = max(Double(points.height) * scale, 2)
        let maxSide = 4096.0, maxPixels = 4096.0 * 2304.0
        let s = min(1, maxSide / w, maxSide / h, (maxPixels / (w * h)).squareRoot())
        w *= s; h *= s
        return (max(2, Int(w) / 2 * 2), max(2, Int(h) / 2 * 2))
    }
}

/// The header in front of every encoded frame. All numbers big-endian.
///
///     tag u8 (2) · flags u8 (bit 0: keyframe) · number u32 · sourceMicros u32
///     pixelWidth u16 · pixelHeight u16 · pointWidth u16 · pointHeight u16
///     keyframes only: count u8, then per parameter set: length u16 + bytes
///     then the H.264 picture, AVCC (4-byte lengths)
struct VideoFrameHeader: Equatable {
    var keyframe: Bool
    var number: UInt32
    /// Time on the source from the window changing on screen to the frame going to the socket.
    var sourceMicros: UInt32
    var pixelWidth: UInt16
    var pixelHeight: UInt16
    var pointWidth: UInt16
    var pointHeight: UInt16
    var parameterSets: [Data] = []

    func encoded(picture: Data) -> Data {
        var d = Data(capacity: 20 + parameterSets.reduce(0) { $0 + $1.count + 2 } + picture.count)
        d.append(WindowWire.video)
        d.append(keyframe ? 1 : 0)
        d.appendBE(number); d.appendBE(sourceMicros)
        d.appendBE(pixelWidth); d.appendBE(pixelHeight); d.appendBE(pointWidth); d.appendBE(pointHeight)
        if keyframe {
            d.append(UInt8(min(parameterSets.count, 255)))
            for p in parameterSets.prefix(255) { d.appendBE(UInt16(min(p.count, 0xFFFF))); d.append(p.prefix(0xFFFF)) }
        }
        d.append(picture)
        return d
    }

    /// Splits a received frame into its header and picture; nil if it is malformed.
    static func decode(_ d: Data) -> (VideoFrameHeader, Data)? {
        var r = ByteReader(d)
        guard r.u8() == WindowWire.video, let flags = r.u8(), let number = r.u32(), let micros = r.u32(),
              let pw = r.u16(), let ph = r.u16(), let qw = r.u16(), let qh = r.u16() else { return nil }
        var h = VideoFrameHeader(keyframe: flags & 1 == 1, number: number, sourceMicros: micros,
                                 pixelWidth: pw, pixelHeight: ph, pointWidth: qw, pointHeight: qh)
        if h.keyframe {
            guard let count = r.u8(), count > 0 else { return nil }
            for _ in 0..<count {
                guard let len = r.u16(), let p = r.bytes(Int(len)) else { return nil }
                h.parameterSets.append(p)
            }
        }
        let picture = r.rest()
        guard !picture.isEmpty, pw > 0, ph > 0 else { return nil }
        return (h, picture)
    }
}

/// The source's send queue: what to do with a new encoded frame. Pure, so it can be tested.
///
/// At most `limit` frames wait. A frame that finds the queue full is dropped, and from then on
/// every frame is dropped until a keyframe comes, because the viewer can't decode a picture
/// whose predecessor never arrived. A keyframe always goes, and replaces whatever was waiting.
struct FrameQueuePolicy {
    var limit = 2
    private(set) var waitingForKeyframe = false

    enum Decision: Equatable { case send, sendAndClearQueue, drop, dropAndAskForKeyframe }

    mutating func admit(keyframe: Bool, queued: Int) -> Decision {
        if keyframe { waitingForKeyframe = false; return queued > 0 ? .sendAndClearQueue : .send }
        if waitingForKeyframe { return .drop }
        if queued >= limit { waitingForKeyframe = true; return .dropAndAskForKeyframe }
        return .send
    }
}

/// Which windows a source offers. Pure, so it can be tested without Screen Recording.
struct WindowCandidate: Equatable {
    var id: UInt32
    var app: String
    var bundleID: String?
    var title: String
    var layer: Int
    var onScreen: Bool
    var width: Double
    var height: Double
}

enum WindowOffer {
    /// Apps never offered: password managers and KMctrl itself.
    static let excludedBundleIDs: Set<String> = [
        "com.apple.keychainaccess", "com.apple.Passwords",
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop", "com.lastpass.LastPass", "in.sinew.Enpass-Desktop",
    ]

    static func offered(_ all: [WindowCandidate], ownBundleID: String?) -> [SharedWindow] {
        all.filter { c in
            guard c.layer == 0, c.onScreen, c.width >= 120, c.height >= 80 else { return false }
            if let b = c.bundleID, b == ownBundleID || excludedBundleIDs.contains(b) { return false }
            // Untitled windows are mostly helpers and overlays; keep only big ones.
            return !c.title.isEmpty || (c.width >= 400 && c.height >= 300)
        }
        .map { SharedWindow(id: $0.id, app: $0.app, bundleID: $0.bundleID, title: $0.title, width: $0.width, height: $0.height) }
        .sorted { a, b in
            let byApp = a.app.localizedCaseInsensitiveCompare(b.app)
            return byApp == .orderedSame
                ? a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
                : byApp == .orderedAscending
        }
    }
}

/// Running numbers for the viewer's window subtitle.
struct StreamStats {
    private var frames = 0
    private var bytes = 0
    private var micros: [UInt32] = []
    private var since: Double

    init(now: Double) { since = now }

    mutating func record(bytes n: Int, sourceMicros: UInt32) {
        frames += 1; bytes += n; micros.append(sourceMicros)
    }

    /// Once a second: fps, Mbps and the median time on the source in ms; nil until a second passed.
    mutating func sample(now: Double) -> (fps: Int, mbps: Double, sourceMs: Double)? {
        let dt = now - since
        guard dt >= 1 else { return nil }
        let sorted = micros.sorted()
        let median = sorted.isEmpty ? 0 : Double(sorted[sorted.count / 2]) / 1000
        let out = (Int((Double(frames) / dt).rounded()), Double(bytes) * 8 / dt / 1_000_000, median)
        frames = 0; bytes = 0; micros.removeAll(keepingCapacity: true); since = now
        return out
    }

    static func subtitle(fps: Int, mbps: Double, sourceMs: Double, rttMs: Double?) -> String {
        var parts = ["\(fps) fps", String(format: "%.1f Mbps", mbps)]
        if let rtt = rttMs { parts.append(String(format: "about %.0f ms", sourceMs + rtt / 2)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Byte helpers

private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var b = v.bigEndian
        Swift.withUnsafeBytes(of: &b) { append(contentsOf: $0) }
    }
}

private struct ByteReader {
    let d: Data
    var i: Int
    init(_ d: Data) { self.d = d; i = d.startIndex }
    mutating func bytes(_ n: Int) -> Data? {
        guard n >= 0, d.endIndex - i >= n else { return nil }
        defer { i += n }
        return d.subdata(in: i..<(i + n))
    }
    mutating func int<T: FixedWidthInteger>(_: T.Type) -> T? {
        guard let b = bytes(MemoryLayout<T>.size) else { return nil }
        return b.reduce(T(0)) { ($0 << 8) | T($1) }
    }
    mutating func u8() -> UInt8? { int(UInt8.self) }
    mutating func u16() -> UInt16? { int(UInt16.self) }
    mutating func u32() -> UInt32? { int(UInt32.self) }
    mutating func rest() -> Data { defer { i = d.endIndex }; return d.subdata(in: i..<d.endIndex) }
}

/// The source's target bitrate: a quarter down when frames had to be dropped, a tenth back up
/// after every 5 s without trouble. Pure, so it can be tested.
struct BitrateGovernor {
    let ceiling: Int
    let floor: Int
    private(set) var current: Int
    private var calmSince: Double

    init(ceiling: Int, floor: Int = 3_000_000, now: Double) {
        self.ceiling = ceiling; self.floor = min(floor, ceiling); current = ceiling; calmSince = now
    }

    /// Frames were dropped. The new rate, or nil if it is already at the floor.
    mutating func congested(now: Double) -> Int? {
        calmSince = now
        let next = max(floor, current * 3 / 4)
        guard next != current else { return nil }
        current = next
        return next
    }

    /// A frame went out. The new rate when it is time to creep back up, else nil.
    mutating func calm(now: Double) -> Int? {
        guard current < ceiling, now - calmSince >= 5 else { return nil }
        calmSince = now
        current = min(ceiling, current + max(current / 10, 500_000))
        return current
    }

    /// Where to start: wired links take much more than Wi-Fi.
    static func ceiling(onWiFi: Bool) -> Int { onWiFi ? 12_000_000 : 30_000_000 }
}
