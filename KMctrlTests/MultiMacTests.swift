import XCTest
@testable import KMctrl

/// Two controlled Macs side by side above the ultrawide: home (left) and a second Mac (right).
private enum Pair {
    static let second = ScreenGeometry(x: 0, y: 0, width: 1440, height: 900, widthMM: 286, heightMM: 179)
    static let monitors = [HandoffMonitor(id: 1, screen: Desk.ultrawide, name: "Ultrawide")]
    /// Home left of centre above the ultrawide, the second Mac flush against its right side.
    static func home() -> HandoffLayout { Desk.layout(offsetMM: 100, monitors: monitors) }
    static func secondOffsetMM() -> Double { 100 + Desk.home24.widthMM }
    static func secondTile() -> CGRect {
        HandoffLayout.tile(beside: Desk.ultrawide, edge: .top, offsetMM: secondOffsetMM(), remote: second)
    }
    static func homeWithNeighbour() -> HandoffLayout {
        HandoffLayout(monitors: monitors, remote: Desk.home24, anchorID: 1, edge: .top, offsetMM: 100,
                      neighbours: [HandoffNeighbour(name: "Second", tile: secondTile(), screen: second)])
    }
    static func secondWithNeighbour() -> HandoffLayout {
        HandoffLayout(monitors: monitors, remote: second, anchorID: 1, edge: .top, offsetMM: secondOffsetMM(),
                      neighbours: [HandoffNeighbour(name: "Home", tile: home().tile, screen: Desk.home24)])
    }
}

final class MultiMacHopTests: XCTestCase {
    func testScreensSideBySideHopAcrossTheSideThatTouches() throws {
        let l = Pair.homeWithNeighbour()
        XCTAssertEqual(l.hops.count, 1)
        let hop = try XCTUnwrap(l.hops.first)
        XCTAssertEqual(hop.neighbour, "Second")
        XCTAssertEqual(hop.side, .right)
        // The second screen is shorter: only its height is shared, from the bottom (flush on the ultrawide).
        XCTAssertEqual(hop.span.upperBound, 0, accuracy: 0.5)
        XCTAssertEqual(hop.span.lowerBound, -Pair.secondTile().height, accuracy: 0.5)
    }

    func testTheHopIsAReturnZoneAfterTheWaysBackHome() throws {
        let l = Pair.homeWithNeighbour()
        XCTAssertEqual(l.returnZones.count, l.portals.count + 1)
        let zone = try XCTUnwrap(l.returnZones.last)
        XCTAssertEqual(zone.edge, .right)
        XCTAssertEqual(zone.span[1], Desk.home24.height, accuracy: 0.5)   // home's points, down to its bottom
        XCTAssertNil(l.returnHop(zone: 0))
        XCTAssertEqual(l.returnHop(zone: l.portals.count), 0)
        XCTAssertNil(l.returnHop(zone: nil))
        XCTAssertNil(l.returnHop(zone: 99))
    }

    func testAHopZoneIsNeverTakenForAWayBackHome() {
        let l = Pair.homeWithNeighbour()
        XCTAssertEqual(l.returnPortal(zone: l.portals.count), l.anchorPortal)
    }

    func testCrossingLandsAtTheMatchingPlaceJustInsideTheOtherScreen() throws {
        let l = Pair.homeWithNeighbour()
        // Leaving home at the bottom right corner lands at the second Mac's bottom left.
        let p = try XCTUnwrap(l.hopEntry(0, leaving: CGPoint(x: Desk.home24.width - 1, y: Desk.home24.height - 1)))
        XCTAssertEqual(p.x, HandoffLayout.inset, accuracy: 0.5)
        XCTAssertEqual(p.y, Pair.second.height - 1, accuracy: 1)
        // And back the other way: the second Mac's left side leads to home's right side.
        let back = Pair.secondWithNeighbour()
        XCTAssertEqual(back.hops.first?.side, .left)
        let q = try XCTUnwrap(back.hopEntry(0, leaving: CGPoint(x: 0, y: Pair.second.height - 1)))
        XCTAssertEqual(q.x, Desk.home24.width - 1 - HandoffLayout.inset, accuracy: 0.5)
        XCTAssertGreaterThan(q.y, Desk.home24.height / 2)
    }

    func testScreensApartDontHop() {
        let far = HandoffLayout.tile(beside: Desk.ultrawide, edge: .top, offsetMM: 900, remote: Pair.second)
        let l = HandoffLayout(monitors: Pair.monitors, remote: Desk.home24, anchorID: 1, edge: .top, offsetMM: 100,
                              neighbours: [HandoffNeighbour(name: "Second", tile: far, screen: Pair.second)])
        XCTAssertTrue(l.hops.isEmpty)
        XCTAssertEqual(l.returnZones.count, l.portals.count)
    }

    func testTheSnapshotNamesTheOtherMacs() throws {
        let s = try XCTUnwrap(Pair.homeWithNeighbour().snapshot())
        XCTAssertEqual(s.others?.map(\.name), ["Second"])
        let back = try JSONDecoder().decode(ArrangementSnapshot.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(try XCTUnwrap(back.sanitized).others?.count, 1)
        XCTAssertNil(try XCTUnwrap(Pair.home().snapshot()).others)
    }

    func testImpossibleOtherMacsAreDroppedNotTheArrangement() throws {
        var s = try XCTUnwrap(Pair.homeWithNeighbour().snapshot())
        s.others?.append(.init(name: "Bad", tile: [0, .nan, 1, 1]))
        s.others?.append(.init(name: "Evil\u{202E}\n", tile: [0, 0, 10, 10]))
        let clean = try XCTUnwrap(s.sanitized)
        XCTAssertEqual(clean.others?.count, 2)
        XCTAssertFalse(clean.others?.last?.name.contains("\n") ?? true)
    }
}

final class PlacementTests: XCTestCase {
    private let home = PeerPlacement(edge: .top, displayID: 1, identity: nil, offsetMM: 100, remoteScreen: Desk.home24)

    func testAMacThatHasNoPlaceYetGoesWhereItOverlapsNothing() throws {
        let taken = [home.tile(among: Desk.monitors)!]
        let p = PeerPlacement.free(monitors: Desk.monitors, remote: Pair.second, taken: taken, preferred: home)
        let t = try XCTUnwrap(p.tile(among: Desk.monitors))
        XCTAssertFalse(taken.contains { HandoffLayout.overlaps($0, t) })
        XCTAssertFalse(Desk.monitors.contains { HandoffLayout.overlaps($0.screen.rect, t) })
    }

    func testThePreferredPlaceIsKeptWhenItIsFree() {
        let p = PeerPlacement.free(monitors: Desk.monitors, remote: Desk.home24, taken: [], preferred: home)
        XCTAssertEqual(p, home)
    }

    func testOverlapIgnoresScreensThatOnlyTouch() {
        let a = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertFalse(HandoffLayout.overlaps(a, CGRect(x: 100, y: 0, width: 50, height: 50)))
        XCTAssertFalse(HandoffLayout.overlaps(a, CGRect(x: 99, y: 0, width: 50, height: 50)))
        XCTAssertTrue(HandoffLayout.overlaps(a, CGRect(x: 50, y: 50, width: 100, height: 100)))
    }

    private let ultrawide = [HandoffMonitor(id: 1, screen: Desk.ultrawide, name: "Ultrawide")]
    private func onTop(_ mm: Double, _ screen: ScreenGeometry) -> PeerPlacement {
        PeerPlacement(edge: .top, displayID: 1, identity: nil, offsetMM: mm, remoteScreen: screen)
    }

    func testDroppedOnAnotherMacItMovesBesideIt() throws {
        let other = try XCTUnwrap(onTop(100, Desk.home24).tile(among: ultrawide))
        let p = try XCTUnwrap(PeerPlacement.snapped(onTop(500, Pair.second), monitors: ultrawide, others: [other]))
        let t = try XCTUnwrap(p.tile(among: ultrawide))
        XCTAssertFalse(HandoffLayout.overlaps(t, other))
        XCTAssertEqual(t.minX, other.maxX, accuracy: 1)          // flush against it: the way across
    }

    func testDroppedCloseToAnotherMacItSnapsFlush() throws {
        let other = try XCTUnwrap(onTop(100, Desk.home24).tile(among: ultrawide))
        let p = try XCTUnwrap(PeerPlacement.snapped(onTop(100 + 529 + 8, Pair.second), monitors: ultrawide, others: [other]))
        XCTAssertEqual(try XCTUnwrap(p.tile(among: ultrawide)).minX, other.maxX, accuracy: 1)
    }

    func testDroppedFarFromOthersItStaysPut() throws {
        let other = try XCTUnwrap(onTop(100, Desk.home24).tile(among: ultrawide))
        let p = onTop(900, Pair.second)
        XCTAssertEqual(PeerPlacement.snapped(p, monitors: ultrawide, others: [other]), p)
    }

    func testNoRoomBetweenTwoMacsIsRefused() throws {
        let a = try XCTUnwrap(onTop(0, Desk.home24).tile(among: ultrawide))       // 0–529 mm
        let b = try XCTUnwrap(onTop(600, Desk.home24).tile(among: ultrawide))     // 600–1129 mm
        // A 286 mm screen dropped into the 71 mm gap can't fit either side without overlapping.
        XCTAssertNil(PeerPlacement.snapped(onTop(540, Pair.second), monitors: ultrawide, others: [a, b]))
    }

    @MainActor func testABiggerScreenThanGuessedIsMovedOffTheMacBesideIt() throws {
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "kmctrl.tests.\(UUID())")))
        // Placed flush right of home while its size was the 24" guess; it turns out wider.
        settings.placements = ["Home": onTop(100, Desk.home24),
                               "Second": PeerPlacement(edge: .top, displayID: 1, identity: nil,
                                                       offsetMM: 100 + Desk.home24.widthMM, remoteScreen: nil)]
        let wide = ScreenGeometry(x: 0, y: 0, width: 3440, height: 1440, widthMM: 800, heightMM: 335)
        settings.remoteScreenChanged(wide, for: "Second", monitors: ultrawide)
        let home = try XCTUnwrap(settings.placements["Home"]?.tile(among: ultrawide))
        let second = try XCTUnwrap(settings.placements["Second"]?.tile(among: ultrawide))
        XCTAssertFalse(HandoffLayout.overlaps(home, second))
        let saved = settings.placements["Second"]?.remoteScreen
        XCTAssertEqual(saved, wide)
    }

    func testPlacementsAreSavedPerMac() throws {
        let data = try JSONEncoder().encode(["Home": home])
        XCTAssertEqual(try JSONDecoder().decode([String: PeerPlacement].self, from: data)["Home"], home)
    }
}
