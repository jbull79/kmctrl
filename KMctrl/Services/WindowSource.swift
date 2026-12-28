import AppKit
import ApplicationServices
import ScreenCaptureKit

/// The source's end of window sharing: answers viewers that ask for a window, and keeps track of
/// what is being shared so the UI can show it and stop it.
@MainActor
final class WindowShareService: ObservableObject {
    /// One line per window being shared, e.g. "Safari — Apple, to Work Mac".
    @Published private(set) var sharing: [String] = []
    private var sessions: [ObjectIdentifier: AnyObject] = [:]
    private var labels: [ObjectIdentifier: String] = [:]
    private var stoppers: [ObjectIdentifier: () -> Void] = [:]
    private let settings: AppSettings

    init(settings: AppSettings) { self.settings = settings }

    /// Why this Mac can't share windows right now, or nil if it can.
    static func blocker(thisMac: String) -> String? {
        guard #available(macOS 12.3, *) else { return "\(thisMac) needs macOS 12.3 or later to share windows." }
        guard CGPreflightScreenCaptureAccess() else {
            return "KMctrl on \(thisMac) isn't allowed to record the screen. Allow it in System Settings → Privacy & Security → Screen Recording on \(thisMac), then try again."
        }
        guard AXIsProcessTrusted() else {
            return "KMctrl on \(thisMac) doesn't have Accessibility, which it needs to pass on your clicks and typing. Allow it in System Settings → Privacy & Security → Accessibility on \(thisMac)."
        }
        return nil
    }

    /// A viewer opened a window session (hello already read). Runs until it ends.
    func accept(_ link: PeerLink, trusted: Bool) async {
        let me = settings.deviceName
        func refuse(_ reason: String) {
            DebugLog.log("window: refused \(link.remoteName) — \(reason)", .warn)
            link.sendWindowMessage(WindowMessage(kind: .windows, version: WindowWire.version, accepted: false, reason: reason))
            link.cancel()
        }
        guard settings.remoteWindowsEnabled else { return refuse("Remote windows is turned off on \(me). Turn it on in KMctrl's Settings there (General → Experimental).") }
        guard settings.shareWindows else { return refuse("Sharing windows is turned off on \(me). Turn it on in KMctrl's main window there.") }
        guard trusted else { return refuse("\(me) shares windows only with Macs it trusts. Control \(me) from this Mac once first.") }
        if let why = Self.blocker(thisMac: me) { return refuse(why) }
        guard #available(macOS 12.3, *) else { return }
        let session = WindowSourceSession(link: link)
        let id = ObjectIdentifier(session)
        sessions[id] = session
        stoppers[id] = { [weak session] in session?.stop(reason: "\(me) stopped sharing.") }
        session.onSharing = { [weak self] label in
            guard let self else { return }
            self.labels[id] = label.map { "\($0), to \(link.remoteName)" }
            self.publish()
        }
        await session.run()
        sessions[id] = nil; labels[id] = nil; stoppers[id] = nil
        publish()
    }

    func stopAll() { stoppers.values.forEach { $0() } }

    private func publish() { sharing = labels.values.sorted() }
}

/// One shared window: capture → encode → send, and the viewer's input back.
@available(macOS 12.3, *)
@MainActor
final class WindowSourceSession {
    let link: PeerLink
    var onSharing: ((String?) -> Void)?

    private var offered: [SCWindow] = []
    private var window: SCWindow?
    private var bounds = CGRect.zero
    private var pixels = (width: 0, height: 0)
    private var pid: pid_t = 0
    private var capture: WindowCapture?
    private var pipeline: WindowPipeline?
    private let injector = WindowInputInjector()
    private var timers: [Timer] = []
    private var cursorShape = ""
    private var ended = false
    /// Small replies go out from here, never the main thread: on a slow link a write can wait
    /// behind a video frame, and the UI mustn't wait with it.
    private let replies = DispatchQueue(label: "kmctrl.window.reply", qos: .userInteractive)

    init(link: PeerLink) { self.link = link }

    private func reply(_ m: WindowMessage) {
        let link = link
        replies.async { link.sendWindowMessage(m) }
    }

    func run() async {
        do {
            let list = try await shareable()
            link.sendWindowMessage(WindowMessage(kind: .windows, version: WindowWire.version, accepted: true, windows: list))
            DebugLog.log("window: offered \(list.count) windows to \(link.remoteName)")
            // The viewer pings every second; silence this long means it's gone.
            link.stream.setReadTimeout(10)
            while !ended {
                let data = try await link.receiveSecure()
                guard data.first == WindowWire.json,
                      let m = try? JSONDecoder().decode(WindowMessage.self, from: data.dropFirst()) else { continue }
                await handle(m)
            }
        } catch {
            if !ended { DebugLog.log("window: \(link.remoteName) went away — \(error.localizedDescription)") }
        }
        teardown()
    }

    func stop(reason: String) {
        guard !ended else { return }
        ended = true
        reply(WindowMessage(kind: .ended, reason: reason))
        // Give the goodbye a moment, then close; closing also frees a write stuck on a dead link.
        let link = link
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { link.cancel() }
    }

    private func handle(_ m: WindowMessage) async {
        switch m.kind {
        case .pick:
            guard window == nil, let id = m.windowID else { return }
            await start(windowID: id)
        case .input:
            guard let i = m.input, window != nil else { return }
            await injector.apply(i, bounds: bounds, pid: pid)
        case .keyframe:
            pipeline?.requestKeyframe()
        case .ping:
            reply(WindowMessage(kind: .pong, time: m.time))
        case .ended:
            ended = true
        case .windows, .cursor, .pong:
            break
        }
    }

    private func shareable() async throws -> [SharedWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        offered = content.windows
        let candidates = content.windows.map {
            WindowCandidate(id: $0.windowID, app: $0.owningApplication?.applicationName ?? "",
                            bundleID: $0.owningApplication?.bundleIdentifier, title: $0.title ?? "",
                            layer: $0.windowLayer, onScreen: $0.isOnScreen,
                            width: Double($0.frame.width), height: Double($0.frame.height))
        }
        return WindowOffer.offered(candidates, ownBundleID: Bundle.main.bundleIdentifier)
    }

    private func start(windowID: UInt32) async {
        // Only a window that was on offer, re-checked against the same rules.
        let allowed = (try? await shareable())?.contains { $0.id == windowID } ?? false
        guard allowed, let w = offered.first(where: { $0.windowID == windowID }) else {
            return stop(reason: "That window isn't available any more.")
        }
        // Input is scoped to the window's app, so a window without one isn't shared.
        guard let owner = w.owningApplication?.processID, owner > 0 else {
            return stop(reason: "That window doesn't belong to an app KMctrl can share.")
        }
        window = w
        bounds = w.frame
        pid = owner
        let pixels = WindowGeometry.capturePixels(points: bounds.size, scale: Self.scale(at: bounds))
        self.pixels = pixels
        let onWiFi = link.localAddress.flatMap(LocalNetwork.medium(of:)) == .wifi
        let pipe = WindowPipeline(link: link, fps: 60, bitrate: BitrateGovernor.ceiling(onWiFi: onWiFi))
        pipe.setPointSize(bounds.size)
        pipe.onFailed = { [weak self] in Task { @MainActor in self?.stop(reason: "The connection stalled.") } }
        let cap = WindowCapture(window: w, fps: 60, pixels: pixels)
        cap.onFrame = { [weak pipe] pixels, shownNs in pipe?.handle(pixels, shownNs: shownNs) }
        cap.onStop = { [weak self] why in Task { @MainActor in self?.stop(reason: "Sharing stopped on the other Mac: \(why)") } }
        do {
            try await cap.start()
        } catch {
            return stop(reason: "Couldn't capture that window: \(error.localizedDescription)")
        }
        capture = cap; pipeline = pipe
        let label = w.title.map { $0.isEmpty ? (w.owningApplication?.applicationName ?? "a window") : "\(w.owningApplication?.applicationName ?? "") — \($0)" }
            ?? (w.owningApplication?.applicationName ?? "a window")
        DebugLog.log("window: sharing “\(label)” with \(link.remoteName), \(pixels.width)×\(pixels.height) px, \(onWiFi ? "Wi-Fi" : "wired") rate")
        onSharing?(label)
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.followWindow() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.followCursor() }
        })
    }

    /// Track the window's position (for input) and size (for capture); end when it closes.
    private func followWindow() {
        guard let w = window, !ended else { return }
        guard let info = (CGWindowListCreateDescriptionFromArray([NSNumber(value: w.windowID)] as CFArray) as? [[CFString: Any]])?.first,
              let dict = info[kCGWindowBounds] as? NSDictionary, let now = CGRect(dictionaryRepresentation: dict) else {
            return stop(reason: "The window closed.")
        }
        bounds = now
        guard now.width >= 2, now.height >= 2 else { return }
        // A new size, or a move to a screen with another scale: capture at the new pixel size.
        let next = WindowGeometry.capturePixels(points: now.size, scale: Self.scale(at: now))
        guard next != pixels else { return }
        pixels = next
        pipeline?.setPointSize(now.size)
        let cap = capture
        Task { await cap?.resize(to: next) }
    }

    private func followCursor() {
        guard !ended, let current = NSCursor.currentSystem else { return }
        let name = CursorShapes.name(of: current)
        guard name != cursorShape else { return }
        cursorShape = name
        reply(WindowMessage(kind: .cursor, cursor: name))
    }

    private func teardown() {
        ended = true
        timers.forEach { $0.invalidate() }; timers.removeAll()
        capture?.stop(); capture = nil
        pipeline?.stop(); pipeline = nil
        injector.releaseAll()
        link.cancel()
        if window != nil { DebugLog.log("window: stopped sharing with \(link.remoteName)") }
        onSharing?(nil)
    }

    /// Backing scale of the screen showing most of `rect` (global, top-left origin).
    static func scale(at rect: CGRect) -> Double {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let best = NSScreen.screens.max { a, b in
            func overlap(_ s: NSScreen) -> CGFloat {
                let f = s.frame
                let cg = CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
                let i = cg.intersection(rect)
                return i.isNull ? 0 : i.width * i.height
            }
            return overlap(a) < overlap(b)
        }
        return Double(best?.backingScaleFactor ?? 2)
    }
}

/// Capture queue → encoder → send queue, off the main thread. The encoder is made (again) for
/// whatever size the frames come in, so a resized window just works.
final class WindowPipeline: @unchecked Sendable {
    private let lock = NSLock()
    private let fps: Int
    private var encoder: WindowEncoder?
    private var governor: BitrateGovernor
    private let sender: FrameSender
    var onFailed: (() -> Void)? {
        get { sender.onFailed }
        set { sender.onFailed = newValue }
    }

    init(link: PeerLink, fps: Int, bitrate: Int) {
        self.fps = fps
        governor = BitrateGovernor(ceiling: bitrate, now: HostClock.seconds())
        sender = FrameSender(link: link)
        sender.onDropped = { [weak self] in self?.congested() }
        sender.onSent = { [weak self] in self?.calm() }
    }

    func setPointSize(_ size: CGSize) { sender.setPointSize(size) }

    /// Capture queue.
    func handle(_ pixels: CVPixelBuffer, shownNs: UInt64) {
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        lock.lock()
        if encoder == nil || encoder!.width != Int32(w) || encoder!.height != Int32(h) {
            do {
                let e = try WindowEncoder(width: w, height: h, fps: fps, bitrate: governor.current)
                e.onFrame = { [sender] frame in sender.push(frame) }
                encoder = e
            } catch {
                DebugLog.log("window: no hardware H.264 encoder for \(w)×\(h) — \(error)", .error)
                encoder = nil
            }
        }
        let e = encoder
        lock.unlock()
        e?.encode(pixels, capturedNs: shownNs)
    }

    func requestKeyframe() { lock.lock(); let e = encoder; lock.unlock(); e?.requestKeyframe() }

    func stop() { sender.stop(); lock.lock(); encoder = nil; lock.unlock() }

    private func congested() {
        lock.lock(); let rate = governor.congested(now: HostClock.seconds()); let e = encoder; lock.unlock()
        e?.requestKeyframe()
        if let rate { e?.setBitrate(rate); DebugLog.log("window: frames dropped on a slow link, now \(rate / 1_000_000) Mbps") }
    }

    private func calm() {
        lock.lock(); let rate = governor.calm(now: HostClock.seconds()); let e = encoder; lock.unlock()
        if let rate { e?.setBitrate(rate) }
    }
}

extension HostClock {
    static func seconds() -> Double { Double(nowNs()) / 1_000_000_000 }
}

/// Sends encoded frames in order on its own thread, keeping the queue short (`FrameQueuePolicy`)
/// and the kernel's shorter (`TCP_NOTSENT_LOWAT`), so a slow link costs dropped frames rather
/// than a growing delay.
final class FrameSender: @unchecked Sendable {
    private let link: PeerLink
    private let cond = NSCondition()
    private var queue: [EncodedFrame] = []
    private var policy = FrameQueuePolicy()
    private var stopped = false
    private var number: UInt32 = 0
    private var points = (width: UInt16(0), height: UInt16(0))
    var onDropped: (() -> Void)?
    var onSent: (() -> Void)?
    var onFailed: (() -> Void)?

    /// Give up after this long without the socket taking anything.
    static let stallLimitMs: Int32 = 5000

    init(link: PeerLink) {
        self.link = link
        if let posix = link.stream as? POSIXByteStream {
            posix.setNotSentLowWater(64 * 1024)
            posix.setInteractiveVideo()
        }
        let t = Thread { [weak self] in self?.loop() }
        t.name = "kmctrl.window.send"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func setPointSize(_ s: CGSize) {
        cond.lock()
        points = (UInt16(clamping: Int(s.width.rounded())), UInt16(clamping: Int(s.height.rounded())))
        cond.unlock()
    }

    func push(_ f: EncodedFrame) {
        cond.lock()
        var dropped = false
        switch policy.admit(keyframe: f.keyframe, queued: queue.count) {
        case .send: queue.append(f)
        case .sendAndClearQueue: queue = [f]
        case .drop: break
        case .dropAndAskForKeyframe: dropped = true
        }
        cond.signal()
        cond.unlock()
        if dropped { onDropped?() }
    }

    func stop() {
        cond.lock(); stopped = true; queue.removeAll(); cond.broadcast(); cond.unlock()
    }

    private func loop() {
        let posix = link.stream as? POSIXByteStream
        while true {
            cond.lock()
            while queue.isEmpty && !stopped { cond.wait() }
            if stopped { cond.unlock(); return }
            let f = queue.removeFirst()
            number &+= 1
            let n = number, pts = points
            cond.unlock()

            // Wait here, not in the kernel, so newer frames can still replace this one.
            var waited: Int32 = 0
            while let posix, !posix.waitWritable(ms: 50) {
                waited += 50
                cond.lock(); let s = stopped; cond.unlock()
                if s { return }
                if waited >= Self.stallLimitMs { onFailed?(); return }
            }
            let micros = UInt32(clamping: (HostClock.nowNs() &- min(f.capturedNs, HostClock.nowNs())) / 1000)
            let header = VideoFrameHeader(keyframe: f.keyframe, number: n, sourceMicros: micros,
                                          pixelWidth: UInt16(clamping: f.width), pixelHeight: UInt16(clamping: f.height),
                                          pointWidth: pts.width, pointHeight: pts.height, parameterSets: f.parameterSets)
            guard link.sendWindowSync(header.encoded(picture: f.picture)) else { onFailed?(); return }
            onSent?()
        }
    }
}

/// Pointer shapes by name, so the viewer can show the same one. Unknown shapes read as the arrow.
enum CursorShapes {
    private static let known: [(String, NSCursor)] = [
        ("arrow", .arrow), ("iBeam", .iBeam), ("pointingHand", .pointingHand), ("openHand", .openHand),
        ("closedHand", .closedHand), ("crosshair", .crosshair), ("resizeLeftRight", .resizeLeftRight),
        ("resizeUpDown", .resizeUpDown), ("resizeLeft", .resizeLeft), ("resizeRight", .resizeRight),
        ("resizeUp", .resizeUp), ("resizeDown", .resizeDown), ("notAllowed", .operationNotAllowed),
        ("dragCopy", .dragCopy), ("dragLink", .dragLink), ("contextualMenu", .contextualMenu),
        ("iBeamVertical", .iBeamCursorForVerticalLayout),
    ]

    @MainActor private static var fingerprints: [Int: String] = {
        var out: [Int: String] = [:]
        for (name, c) in known { if let f = fingerprint(c) { out[f] = out[f] ?? name } }
        return out
    }()

    private static func fingerprint(_ c: NSCursor) -> Int? {
        guard let tiff = c.image.tiffRepresentation else { return nil }
        var h = Hasher()
        h.combine(tiff); h.combine(c.hotSpot.x); h.combine(c.hotSpot.y)
        return h.finalize()
    }

    /// Size and hot spot alone: still tells the common shapes apart when the system draws them
    /// at another scale (a bigger pointer in Accessibility settings) and the pictures differ.
    @MainActor private static var outlines: [String: String] = {
        var out: [String: String] = [:]
        for (name, c) in known { out[outline(c)] = out[outline(c)] ?? name }
        return out
    }()

    private static func outline(_ c: NSCursor) -> String {
        let s = c.image.size, h = c.hotSpot
        let r = s.width > 0 ? 32 / s.width : 1   // compare at one size
        return "\(Int((s.height * r).rounded()))/\(Int((h.x * r).rounded()))/\(Int((h.y * r).rounded()))"
    }

    @MainActor static func name(of c: NSCursor) -> String {
        fingerprint(c).flatMap { fingerprints[$0] } ?? outlines[outline(c)] ?? "arrow"
    }

    static func cursor(named name: String) -> NSCursor {
        known.first { $0.0 == name }?.1 ?? .arrow
    }
}
