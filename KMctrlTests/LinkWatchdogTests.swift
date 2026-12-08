import XCTest
@testable import KMctrl

/// The controller's check that the other Mac still answers. On 2026-12-08 a firewall update
/// on the controlled Mac swapped its network extension under an open connection: TCP still
/// answered keepalives, but nothing sent on the link arrived for 30 minutes, so the pointer
/// vanished into a Mac that never saw it.
final class LinkWatchdogTests: XCTestCase {
    func testAnsweredLinkIsFine() {
        var w = LinkWatchdog(now: 0)
        for t in stride(from: 1.0, through: 60, by: 1) {
            w.heard(at: t - 0.5)
            XCTAssertNil(w.check(at: t, capturing: true))
            XCTAssertNil(w.check(at: t, capturing: false))
        }
    }

    func testSilenceWhileDrivingIsCaughtWithinSeconds() {
        var w = LinkWatchdog(now: 0)
        for t in 1...10 { w.heard(at: Double(t)); XCTAssertNil(w.check(at: Double(t), capturing: false)) }
        w.captureBegan(at: 10)
        XCTAssertNil(w.check(at: 11, capturing: true))
        XCTAssertNil(w.check(at: 12, capturing: true))
        let silent = w.check(at: 13, capturing: true)
        XCTAssertNotNil(silent)
        XCTAssertEqual(silent ?? 0, 3, accuracy: 0.001)
    }

    func testSilenceWhileIdleIsGivenLonger() {
        var w = LinkWatchdog(now: 0)
        for t in 1...15 { XCTAssertNil(w.check(at: Double(t), capturing: false), "t=\(t)") }
        XCTAssertNotNil(w.check(at: 16, capturing: false))
    }

    func testStartingToDriveDoesNotCountTheIdleQuietBeforeIt() {
        // Idle pings go out every few seconds, so the last answer can be older than the
        // driving limit at the moment the pointer crosses.
        var w = LinkWatchdog(now: 0)
        w.heard(at: 1)
        for t in 1...5 { XCTAssertNil(w.check(at: Double(t), capturing: false)) }
        w.captureBegan(at: 5.5)
        XCTAssertNil(w.check(at: 6, capturing: true))
    }

    func testAPauseInTheChecksIsNotSilence() {
        // This Mac slept, or its main thread stalled: the gap says nothing about the link.
        var w = LinkWatchdog(now: 0)
        XCTAssertNil(w.check(at: 1, capturing: false))
        XCTAssertNil(w.check(at: 120, capturing: false))
        XCTAssertNil(w.check(at: 121, capturing: true))
        XCTAssertNotNil(w.check(at: 124, capturing: true))   // but real silence after it still counts
    }

    func testHeartbeatEveryFewSecondsWhileIdle() {
        var w = LinkWatchdog(now: 0)
        var sent: [Double] = []
        for t in 1...20 where w.heartbeatDue(at: Double(t)) { sent.append(Double(t)) }
        XCTAssertEqual(sent, [5, 10, 15, 20])
    }

    func testIdleLimitOutlastsTwoMissedHeartbeats() {
        XCTAssertGreaterThan(LinkWatchdog.idleLimit, LinkWatchdog.heartbeat * 2)
        XCTAssertLessThan(LinkWatchdog.captureLimit, LinkWatchdog.idleLimit)
    }
}
