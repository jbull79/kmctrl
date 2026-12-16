import XCTest
@testable import KMctrl

/// Ethernet before Wi-Fi, every time, at both ends.
final class LinkPathTests: XCTestCase {
    private let wired = LANAddress(name: "en7", ip: "192.168.1.50", medium: .ethernet)
    private let wifi = LANAddress(name: "en0", ip: "192.168.1.214", medium: .wifi)
    private let home: [String: LinkMedium] = ["192.168.1.249": .ethernet, "192.168.1.68": .wifi]

    // MARK: Dial order

    func testEthernetIsDialledFirstWhateverOrderItWasFoundIn() {
        for found in [["192.168.1.68", "192.168.1.249"], ["192.168.1.249", "192.168.1.68"]] {
            XCTAssertEqual(LinkRoute.dialOrder(found, media: home, local: [wired, wifi]), ["192.168.1.249", "192.168.1.68"])
        }
    }

    func testAnAddressOfUnknownKindGoesBetweenThem() {
        XCTAssertEqual(LinkRoute.dialOrder(["192.168.1.68", "192.168.1.9", "192.168.1.249"], media: home, local: [wired]),
                       ["192.168.1.249", "192.168.1.9", "192.168.1.68"])
    }

    /// A phone on USB or a lab network is "Ethernet" too, but not one the other Mac is on.
    func testEthernetOnANetworkWeAreNotOnComesAfterWiFiThatWeAre() {
        let media: [String: LinkMedium] = ["172.20.10.2": .ethernet, "192.168.1.68": .wifi]
        XCTAssertEqual(LinkRoute.dialOrder(["172.20.10.2", "192.168.1.68"], media: media, local: [wifi]),
                       ["192.168.1.68", "172.20.10.2"])
    }

    func testSelfAssignedAddressesStayLast() {
        XCTAssertEqual(LinkRoute.dialOrder(["169.254.3.4", "192.168.1.68"], media: ["169.254.3.4": .ethernet, "192.168.1.68": .wifi],
                                           local: [wifi]), ["192.168.1.68", "169.254.3.4"])
    }

    func testWithNothingKnownTheOrderIsKept() {
        XCTAssertEqual(LinkRoute.dialOrder(["10.0.0.9", "10.0.0.7"], media: [:], local: []), ["10.0.0.9", "10.0.0.7"])
    }

    // MARK: Is there something better?

    func testEthernetAtBothEndsBeatsWiFiAtEither() {
        for path in [LinkPath(here: .ethernet, there: .wifi), LinkPath(here: .wifi, there: .ethernet), LinkPath(here: .wifi, there: .wifi)] {
            XCTAssertEqual(LinkRoute.better(than: path, ["192.168.1.68", "192.168.1.249"], media: home, local: [wifi, wired]),
                           path.there == .wifi && path.here == .wifi ? ["192.168.1.249", "192.168.1.68"] : ["192.168.1.249"])
        }
    }

    func testNothingBeatsEthernet() {
        XCTAssertEqual(LinkRoute.better(than: LinkPath(here: .ethernet, there: .ethernet), ["192.168.1.249"], media: home, local: [wired]), [])
    }

    func testOneEndOnEthernetBeatsNone() {
        XCTAssertEqual(LinkRoute.better(than: LinkPath(here: .wifi, there: .wifi), ["192.168.1.249", "192.168.1.68"], media: home, local: [wifi]),
                       ["192.168.1.249"])
    }

    func testWithOnlyWiFiThereIsNothingToMoveTo() {
        XCTAssertEqual(LinkRoute.better(than: LinkPath(here: .ethernet, there: .wifi), ["192.168.1.68"],
                                        media: ["192.168.1.68": .wifi], local: [wired]), [])
    }

    /// An older KMctrl doesn't say which address is which.
    func testAnAddressOfUnknownKindIsNotWorthMovingFor() {
        XCTAssertEqual(LinkRoute.better(than: LinkPath(here: .wifi, there: nil), ["192.168.1.249"], media: [:], local: [wired, wifi]), [])
    }

    // MARK: Our own end

    func testEthernetIsUsedWhenTheSystemWouldPickWiFi() {
        XCTAssertEqual(LinkRoute.wiredSource(insteadOf: "192.168.1.214", to: "192.168.1.249", among: [wifi, wired]), wired)
        XCTAssertNil(LinkRoute.wiredSource(insteadOf: "192.168.1.50", to: "192.168.1.249", among: [wifi, wired]))
        XCTAssertNil(LinkRoute.wiredSource(insteadOf: "192.168.1.214", to: "10.0.0.1", among: [wifi, wired]))
    }

    /// A VPN that takes LAN traffic is doing so on purpose.
    func testARouteThroughAVPNIsLeftAlone() {
        XCTAssertNil(LinkRoute.wiredSource(insteadOf: "100.94.250.55", to: "192.168.1.249", among: [wifi, wired]))
        XCTAssertNil(LinkRoute.wiredSource(insteadOf: nil, to: "192.168.1.249", among: [wifi, wired]))
    }

    func testTheNetworkFollowsTheMask() {
        let wide = LANAddress(name: "en0", ip: "10.1.2.3", mask: "255.255.0.0", medium: .wifi)
        XCTAssertTrue(wide.reaches("10.1.200.9"))
        XCTAssertFalse(wide.reaches("10.2.2.3"))
        XCTAssertFalse(wide.reaches("not an address"))
    }

    // MARK: What it says

    func testItSaysWhichMacIsOnWiFi() {
        XCTAssertEqual(LinkPath(here: .ethernet, there: .wifi).summary(other: "Home"), "Over Wi-Fi on Home")
        XCTAssertEqual(LinkPath(here: .wifi, there: nil).summary(other: "Home"), "Over Wi-Fi on this Mac")
        XCTAssertEqual(LinkPath(here: .wifi, there: .wifi).summary(other: "Home"), "Over Wi-Fi on both Macs")
        XCTAssertEqual(LinkPath(here: .ethernet, there: .ethernet).summary(other: "Home"), "Over Ethernet")
        XCTAssertNil(LinkPath(here: .ethernet, there: nil).summary(other: "Home"))
        XCTAssertFalse(LinkPath(here: .ethernet, there: nil).usesWiFi)
    }

    // MARK: What each Mac announces

    /// macOS's service order can put Wi-Fi first; the rule can't depend on it.
    func testEthernetIsListedFirstEvenWhenTheSystemPrefersWiFi() {
        let ranked = LocalNetwork.ranked([(name: "en0", ip: "192.168.1.68"), (name: "en9", ip: "192.168.1.249")],
                                         systemOrder: ["en0", "en9"], media: ["en0": .wifi, "en9": .ethernet])
        XCTAssertEqual(ranked.map(\.name), ["en9", "en0"])
    }

    func testTheAnnouncementSaysWhichAddressIsWhich() {
        let record = BonjourResolver.record(for: [LANAddress(name: "en9", ip: "192.168.1.249", medium: .ethernet),
                                                  LANAddress(name: "en0", ip: "192.168.1.68", medium: .wifi)])
        XCTAssertEqual(record.mapValues { String(decoding: $0, as: UTF8.self) },
                       ["ip": "192.168.1.249", "eth": "192.168.1.249", "wifi": "192.168.1.68"])
        let read = BonjourResolver.addresses(found: ["192.168.1.68"], record: record, port: 51236)
        XCTAssertEqual(read, PeerAddresses(hosts: ["192.168.1.249", "192.168.1.68"], port: 51236,
                                           media: ["192.168.1.249": .ethernet, "192.168.1.68": .wifi]))
    }

    /// A KMctrl before 1.1.2 announces only the address to try first.
    func testAnOlderAnnouncementStillWorks() {
        XCTAssertEqual(BonjourResolver.addresses(found: ["192.168.1.68"], record: ["ip": Data("192.168.1.249".utf8)], port: 7),
                       PeerAddresses(hosts: ["192.168.1.249", "192.168.1.68"], port: 7))
        XCTAssertEqual(BonjourResolver.addresses(found: ["192.168.1.68"], record: [:], port: 7),
                       PeerAddresses(hosts: ["192.168.1.68"], port: 7))
    }

    /// Anyone on the network can announce anything.
    func testAHostileAnnouncementCannotSendUsElsewhereOrFloodTheList() {
        let many = (1...250).map { "192.168.1.\($0)" }.joined(separator: ",")
        let read = BonjourResolver.addresses(found: ["192.168.1.68"], record: ["eth": Data("8.8.8.8,127.0.0.1,junk,\(many)".utf8)], port: 7)
        XCTAssertFalse(read.hosts.contains("8.8.8.8"))
        XCTAssertFalse(read.hosts.contains("127.0.0.1"))
        XCTAssertLessThanOrEqual(read.hosts.count, 1 + BonjourResolver.maxAnnounced)
    }
}
