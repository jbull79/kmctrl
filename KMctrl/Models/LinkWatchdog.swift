import Foundation

/// Decides when a control link has gone quiet. The controlled Mac answers every ping at once
/// (every version does, captured or not), so a link that brings nothing back for a while is
/// dead even when TCP says it isn't. That happens: a firewall's network extension replaced
/// under an open connection (Little Snitch updating itself) holds everything sent on it, while
/// the kernel still answers keepalives — the pointer crossed into a Mac that never saw it.
///
/// Fed from the controller: `heard` for every frame that arrives, `check` once a second.
/// Times are seconds on a monotonic clock.
struct LinkWatchdog {
    /// Silence that ends a session while this Mac drives the other one: pings go out 5×/s then.
    static let captureLimit = 2.5
    /// Silence that ends a session while connected but not driving.
    static let idleLimit = 15.0
    /// Seconds between pings while connected but not driving.
    static let heartbeat = 5.0
    /// A gap between checks longer than this means this Mac slept or stalled, not the link.
    static let pauseLimit = 3.0

    private var lastHeard: Double
    private var lastCheck: Double
    private var lastPing: Double

    init(now: Double) { lastHeard = now; lastCheck = now; lastPing = now }

    /// Something arrived from the other Mac.
    mutating func heard(at now: Double) { lastHeard = max(lastHeard, now) }

    /// The pointer crossed. The quiet between idle pings before it isn't silence; the first
    /// capture ping goes out now and is answered in milliseconds.
    mutating func captureBegan(at now: Double) { lastHeard = max(lastHeard, now) }

    /// Seconds of silence when the link should be given up, else nil.
    mutating func check(at now: Double, capturing: Bool) -> Double? {
        defer { lastCheck = now }
        if now - lastCheck > Self.pauseLimit {      // woke or unstalled: start counting again
            lastHeard = max(lastHeard, now)
            return nil
        }
        let silent = now - lastHeard
        return silent > (capturing ? Self.captureLimit : Self.idleLimit) ? silent : nil
    }

    /// True when an idle ping is due (and counts it as sent).
    mutating func heartbeatDue(at now: Double) -> Bool {
        guard now - lastPing >= Self.heartbeat else { return false }
        lastPing = now
        return true
    }
}
