import XCTest
@testable import KMctrl

final class ReceiveStatsTests: XCTestCase {
    func testOneLinePerSecondWithCountAndMaxGap() {
        var s = ReceiveStats()
        XCTAssertNil(s.record(isMove: true, at: 0.000))
        XCTAssertNil(s.record(isMove: true, at: 0.008))
        XCTAssertNil(s.record(isMove: false, at: 0.300))   // click: counts toward gap, not moves
        XCTAssertNil(s.record(isMove: true, at: 0.310))
        let line = s.record(isMove: true, at: 1.010)
        XCTAssertEqual(line, "control: 4 moves/s received, 5 events, max gap 700 ms")
        XCTAssertNil(s.record(isMove: true, at: 1.020))      // new window
    }

    func testSilentSecondProducesNothing() {
        var s = ReceiveStats()
        XCTAssertNil(s.record(isMove: true, at: 0))
        XCTAssertNotNil(s.record(isMove: true, at: 1.5))
    }

    func testIdleHeartbeatsLogNothing() {
        // The controller pings every few seconds while idle, to notice a dead link.
        var s = ReceiveStats()
        for t in stride(from: 0.0, through: 60, by: 5) {
            XCTAssertNil(s.record(isMove: false, isControl: true, at: t), "t=\(t)")
        }
    }

    func testPingsWhileDrivingStillLog() {
        // No input but pings flowing: the link is fine and the controller sends nothing else.
        var s = ReceiveStats()
        var lines: [String] = []
        for i in 0...6 {
            if let l = s.record(isMove: false, isControl: true, at: Double(i) * 0.2) { lines.append(l) }
        }
        XCTAssertEqual(lines, ["control: 0 moves/s received, 6 events, max gap 200 ms"])
    }

    func testInputAfterAnIdleStretchStillLogs() {
        var s = ReceiveStats()
        XCTAssertNil(s.record(isMove: false, isControl: true, at: 0))
        XCTAssertNotNil(s.record(isMove: false, at: 30))      // the crossing after 30 s idle
    }
}
