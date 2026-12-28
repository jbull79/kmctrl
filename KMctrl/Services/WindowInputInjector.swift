import AppKit
import CoreGraphics

/// A window on the source's screen, front to back, for deciding whose window a click would hit.
struct ScreenWindow: Equatable {
    var pid: pid_t
    var bounds: CGRect
    var layer: Int
    var alpha: Double
    var owner: String
}

/// What a viewer may reach on the source: the shared window's app and nothing else. Pure, so
/// it can be tested.
enum WindowInputScope {
    /// Modifier bits a viewer may set; any other bit in its flags is dropped.
    static let modifiers: CGEventFlags = [.maskAlphaShift, .maskShift, .maskControl, .maskAlternate,
                                          .maskCommand, .maskSecondaryFn, .maskNumericPad, .maskHelp]

    static func flags(_ raw: UInt64) -> CGEventFlags { CGEventFlags(rawValue: raw).intersection(modifiers) }

    /// The app that owns the frontmost visible window at `p`, or nil if none does. The system's
    /// own overlays (the menu-bar recording dot and the like) don't count.
    static func owner(at p: CGPoint, in windows: [ScreenWindow]) -> pid_t? {
        windows.first { $0.alpha > 0.01 && $0.owner != "Window Server" && $0.bounds.contains(p) }?.pid
    }

    /// On-screen windows, front to back.
    static func onScreen() -> [ScreenWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[CFString: Any]] else { return [] }
        return list.compactMap { w in
            guard let dict = w[kCGWindowBounds] as? NSDictionary, let r = CGRect(dictionaryRepresentation: dict),
                  let pid = w[kCGWindowOwnerPID] as? pid_t else { return nil }
            return ScreenWindow(pid: pid, bounds: r, layer: w[kCGWindowLayer] as? Int ?? 0,
                                alpha: w[kCGWindowAlpha] as? Double ?? 1, owner: w[kCGWindowOwnerName] as? String ?? "")
        }
    }
}

/// Replays a viewer's mouse and keyboard on the source, inside the shared window. Needs
/// Accessibility, like the control injector.
///
/// The viewer is allowed the shared window's app, not the whole Mac: keys go to that process
/// only (so system shortcuts like ⌘Tab or ⌘Space don't fire), and a click or scroll goes
/// through only when the window under it belongs to that app. A click on a covered spot first
/// brings the app forward; if something else still covers it, the click is dropped.
@MainActor
final class WindowInputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var held: Set<Int> = []
    private var flags: CGEventFlags = []
    private var last = CGPoint.zero
    private var pid: pid_t = 0
    private var scrollCheck: (at: CGPoint, time: Double, ok: Bool)?
    private var reportedBlock = false

    /// `bounds` is the window's frame in global display points; `pid` owns it.
    func apply(_ raw: WindowInput, bounds: CGRect, pid: pid_t) async {
        guard pid > 0, let i = raw.sanitized() else { return }
        self.pid = pid
        let p = WindowGeometry.sourcePoint(x: i.x, y: i.y, in: bounds)
        switch i.kind {
        case .move:
            last = p
            post(mouse: .mouseMoved, at: p, button: .left)
        case .drag:
            guard held.contains(i.button) else { return }   // only a press that went through
            last = p
            post(mouse: i.button == 1 ? .rightMouseDragged : (i.button == 2 ? .otherMouseDragged : .leftMouseDragged),
                 at: p, button: cgButton(i.button))
        case .down:
            guard await reachable(p) else { return blocked() }
            last = p
            held.insert(i.button)
            post(mouse: i.button == 1 ? .rightMouseDown : (i.button == 2 ? .otherMouseDown : .leftMouseDown),
                 at: p, button: cgButton(i.button), clicks: i.clicks)
        case .up:
            guard held.remove(i.button) != nil else { return }
            last = p
            post(mouse: i.button == 1 ? .rightMouseUp : (i.button == 2 ? .otherMouseUp : .leftMouseUp),
                 at: p, button: cgButton(i.button), clicks: i.clicks)
        case .scroll:
            guard scrollReachable(p) else { return }
            let e = CGEvent(scrollWheelEvent2Source: source, units: i.precise ? .pixel : .line, wheelCount: 2,
                            wheel1: Int32(i.scrollY.rounded()), wheel2: Int32(i.scrollX.rounded()), wheel3: 0)
            e?.location = p
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        case .keyDown, .keyUp:
            if i.kind == .keyDown { bringToFront() }
            flags = WindowInputScope.flags(i.flags)
            let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(i.keyCode), keyDown: i.kind == .keyDown)
            e?.flags = flags
            // Typed text follows the viewer's layout; shortcuts go by key code.
            if i.kind == .keyDown, let chars = i.chars, !chars.isEmpty,
               flags.intersection([.maskCommand, .maskControl]).isEmpty {
                var units = Array(chars.utf16)
                e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            }
            e?.postToPid(pid)
        case .flags:
            flags = WindowInputScope.flags(i.flags)
            let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(i.keyCode), keyDown: true)
            e?.type = .flagsChanged
            e?.flags = flags
            e?.postToPid(pid)
        }
    }

    /// Let go of every button and modifier still held (the viewer went away mid-drag).
    func releaseAll() {
        for b in held {
            post(mouse: b == 1 ? .rightMouseUp : (b == 2 ? .otherMouseUp : .leftMouseUp), at: last, button: cgButton(b), clicks: 1)
        }
        held.removeAll()
        if !flags.isEmpty, pid > 0 {
            flags = []
            let e = CGEvent(keyboardEventSource: source, virtualKey: 0x38, keyDown: false)
            e?.type = .flagsChanged
            e?.flags = []
            e?.postToPid(pid)
        }
    }

    /// The shared app's window is on top at `p`, after bringing the app forward if needed.
    private func reachable(_ p: CGPoint) async -> Bool {
        if WindowInputScope.owner(at: p, in: WindowInputScope.onScreen()) == pid { return true }
        bringToFront()
        for _ in 0..<5 {
            try? await Task.sleep(nanoseconds: 40_000_000)
            if WindowInputScope.owner(at: p, in: WindowInputScope.onScreen()) == pid { return true }
        }
        return false
    }

    /// Scrolls come fast; re-check the window list at most every 150 ms near the same spot.
    private func scrollReachable(_ p: CGPoint) -> Bool {
        let now = HostClock.seconds()
        if let c = scrollCheck, now - c.time < 0.15, abs(c.at.x - p.x) < 8, abs(c.at.y - p.y) < 8 { return c.ok }
        let ok = WindowInputScope.owner(at: p, in: WindowInputScope.onScreen()) == pid
        scrollCheck = (p, now, ok)
        return ok
    }

    private func blocked() {
        guard !reportedBlock else { return }
        reportedBlock = true
        DebugLog.log("window: a click was dropped — another app's window covers the shared one", .warn)
    }

    private func bringToFront() {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        if #available(macOS 14.0, *) { app.activate() } else { app.activate(options: []) }
    }

    /// `clicks` is set on presses and releases only (0 leaves moves alone), so double and
    /// triple clicks reach the app as such.
    private func post(mouse type: CGEventType, at p: CGPoint, button: CGMouseButton, clicks: Int = 0) {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.flags = flags
        if clicks > 0 { e?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        e?.post(tap: .cghidEventTap)
    }

    private func cgButton(_ b: Int) -> CGMouseButton { b == 1 ? .right : (b == 2 ? .center : .left) }
}
