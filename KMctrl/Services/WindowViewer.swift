import AppKit
import AVFoundation

/// The viewer's end of window sharing: asks another Mac which windows it offers, and opens a
/// remote window for the one picked.
@MainActor
final class WindowViewerService: ObservableObject {
    struct Picking: Identifiable {
        let id = UUID()
        var peerName: String
        var windows: [SharedWindow]? = nil
        var error: String? = nil
    }

    @Published var picking: Picking?
    private var pendingLink: PeerLink?
    private var open: [RemoteWindowController] = []

    /// False keeps the viewer side idle (the Experimental switch is off).
    var isEnabled: () -> Bool = { false }

    func choose(from peer: Peer, localName: String) {
        cancelPicking()
        guard isEnabled() else { return }
        picking = Picking(peerName: peer.name)
        let pickID = picking?.id
        Task {
            do {
                let link = try await TransportConnector.shared.connect(to: peer, localName: localName)
                try await link.sendSecureObject(SessionHello(kind: .window, version: WindowWire.version))
                link.stream.setReadTimeout(10)
                let reply: WindowMessage
                do {
                    let data = try await link.receiveSecure()
                    guard data.first == WindowWire.json,
                          let m = try? JSONDecoder().decode(WindowMessage.self, from: data.dropFirst()) else { throw LinkError.malformed }
                    reply = m
                } catch {
                    // A KMctrl that doesn't know window sessions closes the connection.
                    throw ViewerError.tooOld(peer.name)
                }
                link.stream.setReadTimeout(0)
                guard picking?.id == pickID else { link.cancel(); return }
                guard reply.kind == .windows, reply.accepted == true else {
                    link.cancel()
                    picking?.error = reply.reason ?? "\(peer.name) didn't offer any windows."
                    return
                }
                pendingLink = link
                picking?.windows = reply.windows ?? []
            } catch {
                guard picking?.id == pickID else { return }
                picking?.error = error.localizedDescription
            }
        }
    }

    func open(_ window: SharedWindow) {
        guard let link = pendingLink, let peerName = picking?.peerName else { return }
        pendingLink = nil
        picking = nil
        link.sendWindowMessage(WindowMessage(kind: .pick, windowID: window.id))
        let controller = RemoteWindowController(link: link, window: window, peerName: peerName)
        controller.onClose = { [weak self, weak controller] in self?.open.removeAll { $0 === controller } }
        open.append(controller)
        controller.start()
    }

    func cancelPicking() {
        pendingLink?.cancel()
        pendingLink = nil
        picking = nil
    }

    /// Close the picker and every remote window (the feature was switched off).
    func closeAll() {
        cancelPicking()
        open.forEach { $0.close() }
    }

    enum ViewerError: LocalizedError {
        case tooOld(String)
        var errorDescription: String? {
            switch self {
            case .tooOld(let name): return "\(name) didn't answer. It may run an older KMctrl: update it to share windows."
            }
        }
    }
}

/// A window on this Mac showing a window from another Mac. It draws the stream with
/// `AVSampleBufferDisplayLayer` (hardware decode, shown as soon as decoded) and sends mouse and
/// keyboard back.
@MainActor
final class RemoteWindowController: NSObject, NSWindowDelegate {
    private let link: PeerLink
    private let shared: SharedWindow
    private let peerName: String
    private let window: NSWindow
    private let view: RemoteWindowView
    private var pingTimer: Timer?
    private var rttMs: Double?
    private var closed = false
    var onClose: (() -> Void)?
    /// Input and pings go out from here in order, never blocking the main thread.
    private let outgoing = DispatchQueue(label: "kmctrl.window.input", qos: .userInteractive)

    private func send(_ m: WindowMessage) {
        let link = link
        outgoing.async { link.sendWindowMessage(m) }
    }

    init(link: PeerLink, window shared: SharedWindow, peerName: String) {
        self.link = link
        self.shared = shared
        self.peerName = peerName
        let size = Self.initialSize(points: CGSize(width: shared.width, height: shared.height))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        view = RemoteWindowView(frame: NSRect(origin: .zero, size: size))
        super.init()
        window.title = shared.label
        if #available(macOS 11.0, *) { window.subtitle = "On \(peerName)" }
        window.contentView = view
        window.contentAspectRatio = size
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed
        window.center()
        view.picture = CGSize(width: shared.width, height: shared.height)
        view.send = { [weak self] input in
            guard let self, !self.closed else { return }
            self.send(WindowMessage(kind: .input, input: input))
        }
    }

    /// The source's size, made to fit on this Mac's screen.
    static func initialSize(points: CGSize) -> CGSize {
        let visible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let s = min(1, visible.width * 0.92 / max(points.width, 1), (visible.height - 40) * 0.92 / max(points.height, 1))
        return CGSize(width: max(points.width * s, 200), height: max(points.height * s, 120))
    }

    func start() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DebugLog.log("window: viewing “\(shared.label)” from \(peerName)")
        // The source answers every ping within a second; silence this long means it's gone.
        link.stream.setReadTimeout(6)
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.ping() }
        }
        let me = WeakRef(self)
        let reader = StreamReader(link: link, display: FrameDisplay(layer: view.videoLayer))
        reader.onMessage = { m in Task { @MainActor in me.value?.received(m) } }
        reader.onPicture = { points in Task { @MainActor in me.value?.pictureSize(points) } }
        reader.onStats = { line in Task { @MainActor in me.value?.stats(line) } }
        reader.rtt = { await MainActor.run { me.value?.rttMs } }
        Task.detached(priority: .userInitiated) {
            await reader.run()
            await MainActor.run { me.value?.ended(reason: nil) }
        }
    }

    private func ping() {
        guard !closed else { return }
        send(WindowMessage(kind: .ping, time: ControlHost.nowMs()))
    }

    private func received(_ m: WindowMessage) {
        switch m.kind {
        case .cursor: view.remoteCursor = CursorShapes.cursor(named: m.cursor ?? "arrow")
        case .pong:
            if let t = m.time { rttMs = max(0, ControlHost.nowMs() - t) }
        case .ended: ended(reason: m.reason)
        default: break
        }
    }

    private func pictureSize(_ points: CGSize) {
        guard points.width > 0, points.height > 0, points != view.picture else { return }
        view.picture = points
        // Keep the width the user chose; follow the source's new shape.
        let width = window.contentLayoutRect.width
        let size = CGSize(width: width, height: width * points.height / points.width)
        window.contentAspectRatio = points
        window.setContentSize(size)
    }

    private func stats(_ line: String) {
        if #available(macOS 11.0, *), !closed { window.subtitle = "On \(peerName) · \(line)" }
    }

    private func ended(reason: String?) {
        guard !closed else { return }
        if let reason {
            view.showMessage(reason)
            if #available(macOS 11.0, *) { window.subtitle = "On \(peerName) · ended" }
        } else if !view.hasMessage {
            view.showMessage("The connection to \(peerName) ended.")
        }
        shutDown(tellSource: false)
    }

    func close() { window.close() }

    func windowWillClose(_ notification: Notification) {
        shutDown(tellSource: true)
        onClose?()
    }

    func windowDidResignKey(_ notification: Notification) { view.releaseHeldKeys() }

    private func shutDown(tellSource: Bool) {
        guard !closed else { return }
        closed = true
        pingTimer?.invalidate()
        let link = link
        if tellSource {
            send(WindowMessage(kind: .ended, reason: "The viewer closed the window."))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { link.cancel() }
        } else {
            link.cancel()
        }
    }
}

final class WeakRef<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

/// Hands decoded-to-be frames to the display layer. From macOS 14 its renderer takes them on any
/// thread, so a frame goes from the socket to the decoder without waiting for the main thread.
final class FrameDisplay: @unchecked Sendable {
    private let layer: AVSampleBufferDisplayLayer
    private let renderer: AnyObject?

    @MainActor init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
        if #available(macOS 14.0, *) { renderer = layer.sampleBufferRenderer } else { renderer = nil }
    }

    /// False when the decoder had failed and was reset: the caller asks for a keyframe.
    func show(_ sample: CMSampleBuffer) -> Bool {
        if #available(macOS 14.0, *), let r = renderer as? AVSampleBufferVideoRenderer {
            if r.status == .failed || r.requiresFlushToResumeDecoding { r.flush(); return false }
            r.enqueue(sample)
            return true
        }
        let layer = layer
        let box = SampleBox(sample)
        DispatchQueue.main.async {
            if layer.status == .failed { layer.flush() }
            layer.enqueue(box.sample)
        }
        return true
    }
}

private final class SampleBox: @unchecked Sendable {
    let sample: CMSampleBuffer
    init(_ s: CMSampleBuffer) { sample = s }
}

/// Reads one window link: video to the display, everything else to the controller.
private final class StreamReader: @unchecked Sendable {
    let link: PeerLink
    let display: FrameDisplay
    var onMessage: ((WindowMessage) -> Void)?
    var onPicture: ((CGSize) -> Void)?
    var onStats: ((String) -> Void)?
    var rtt: (() async -> Double?)?
    private let builder = VideoSampleBuilder()
    private var stats = StreamStats(now: HostClock.seconds())
    private var points = CGSize.zero
    private var lastKeyframeAsk = 0.0

    init(link: PeerLink, display: FrameDisplay) { self.link = link; self.display = display }

    func run() async {
        while true {
            guard let data = try? await link.receiveSecure() else { return }
            if data.first == WindowWire.json {
                if let m = try? JSONDecoder().decode(WindowMessage.self, from: data.dropFirst()) {
                    onMessage?(m)
                    if m.kind == .ended { return }
                }
                continue
            }
            guard let (header, picture) = VideoFrameHeader.decode(data) else { continue }
            let p = CGSize(width: Double(header.pointWidth), height: Double(header.pointHeight))
            if p != points, p.width > 0 { points = p; onPicture?(p) }
            if let sample = builder.sample(header: header, picture: picture) {
                if !display.show(sample) { askForKeyframe() }
            } else {
                askForKeyframe()
            }
            stats.record(bytes: data.count, sourceMicros: header.sourceMicros)
            if let s = stats.sample(now: HostClock.seconds()) {
                let r = await rtt?()
                onStats?(StreamStats.subtitle(fps: s.fps, mbps: s.mbps, sourceMs: s.sourceMs, rttMs: r))
            }
        }
    }

    private func askForKeyframe() {
        let now = HostClock.seconds()
        guard now - lastKeyframeAsk > 0.5 else { return }
        lastKeyframeAsk = now
        link.sendWindowMessage(WindowMessage(kind: .keyframe))
    }
}

/// Shows the stream and turns mouse and keyboard inside it into `WindowInput`.
final class RemoteWindowView: NSView {
    let videoLayer = AVSampleBufferDisplayLayer()
    var picture = CGSize(width: 16, height: 10) { didSet { window?.invalidateCursorRects(for: self) } }
    var send: ((WindowInput) -> Void)?
    var remoteCursor: NSCursor = .arrow {
        didSet {
            window?.invalidateCursorRects(for: self)
            if let w = window, w.isKeyWindow, pictureRect.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) {
                remoteCursor.set()
            }
        }
    }
    private var message: NSTextField?
    private var heldKeys: Set<UInt16> = []
    private var modifiersDown = false
    private var tracking: NSTrackingArea?

    var hasMessage: Bool { message != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.videoGravity = .resizeAspect
        videoLayer.frame = bounds
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func resetCursorRects() { addCursorRect(pictureRect, cursor: remoteCursor) }
    override func cursorUpdate(with event: NSEvent) { remoteCursor.set() }

    private var pictureRect: CGRect { WindowGeometry.fittedRect(picture: picture, in: bounds.size) }

    func showMessage(_ text: String) {
        message?.removeFromSuperview()
        let f = NSTextField(wrappingLabelWithString: text)
        f.alignment = .center
        f.textColor = .white
        f.font = .systemFont(ofSize: 15, weight: .medium)
        f.frame = bounds.insetBy(dx: 40, dy: bounds.height / 2 - 40)
        f.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        f.wantsLayer = true
        f.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        f.layer?.cornerRadius = 8
        addSubview(f)
        message = f
    }

    // MARK: Mouse

    private func mouse(_ kind: WindowInput.Kind, _ e: NSEvent, button: Int = 0) {
        let p = convert(e.locationInWindow, from: nil)
        guard let f = WindowGeometry.fraction(of: p, picture: picture, view: bounds.size) else { return }
        send?(WindowInput(kind: kind, x: f.x, y: f.y, button: button, clicks: max(e.clickCount, 1),
                          flags: e.cgEvent?.flags.rawValue ?? 0))
    }

    override func mouseMoved(with e: NSEvent) { mouse(.move, e) }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); mouse(.down, e) }
    override func mouseUp(with e: NSEvent) { mouse(.up, e) }
    override func mouseDragged(with e: NSEvent) { mouse(.drag, e) }
    override func rightMouseDown(with e: NSEvent) { mouse(.down, e, button: 1) }
    override func rightMouseUp(with e: NSEvent) { mouse(.up, e, button: 1) }
    override func rightMouseDragged(with e: NSEvent) { mouse(.drag, e, button: 1) }
    override func otherMouseDown(with e: NSEvent) { mouse(.down, e, button: 2) }
    override func otherMouseUp(with e: NSEvent) { mouse(.up, e, button: 2) }
    override func otherMouseDragged(with e: NSEvent) { mouse(.drag, e, button: 2) }

    override func scrollWheel(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let f = WindowGeometry.fraction(of: p, picture: picture, view: bounds.size) else { return }
        let precise = e.hasPreciseScrollingDeltas
        send?(WindowInput(kind: .scroll, x: f.x, y: f.y, scrollX: e.scrollingDeltaX, scrollY: e.scrollingDeltaY,
                          precise: precise, flags: e.cgEvent?.flags.rawValue ?? 0))
    }

    // MARK: Keyboard (everything goes to the other Mac, shortcuts included)

    private func key(_ kind: WindowInput.Kind, _ e: NSEvent) {
        send?(WindowInput(kind: kind, keyCode: Int(e.keyCode), flags: e.cgEvent?.flags.rawValue ?? 0,
                          chars: kind == .keyDown ? e.characters : nil))
    }

    override func keyDown(with e: NSEvent) { heldKeys.insert(e.keyCode); key(.keyDown, e) }
    override func keyUp(with e: NSEvent) { heldKeys.remove(e.keyCode); key(.keyUp, e) }
    override func flagsChanged(with e: NSEvent) {
        modifiersDown = !e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty
        send?(WindowInput(kind: .flags, keyCode: Int(e.keyCode), flags: e.cgEvent?.flags.rawValue ?? 0))
    }

    /// ⌘ shortcuts reach a view here, before the menu bar. AppKit sends no key up for them, so
    /// send it straight after.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, window?.isKeyWindow == true, window?.firstResponder === self else { return false }
        key(.keyDown, e)
        send?(WindowInput(kind: .keyUp, keyCode: Int(e.keyCode), flags: e.cgEvent?.flags.rawValue ?? 0))
        return true
    }

    /// The window lost focus with keys down: let go of them on the other Mac.
    func releaseHeldKeys() {
        for k in heldKeys { send?(WindowInput(kind: .keyUp, keyCode: Int(k))) }
        heldKeys.removeAll()
        if modifiersDown { send?(WindowInput(kind: .flags, keyCode: 0x37, flags: 0)); modifiersDown = false }
    }
}
