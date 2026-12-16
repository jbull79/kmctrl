import Foundation

/// What carries one end of a link. A Thunderbolt cable between Macs counts as Ethernet: wired.
enum LinkMedium: String {
    case ethernet, wifi
}

/// What each end of a control link runs over. An end is nil when it isn't known (a KMctrl before
/// 1.1.2 doesn't say, and an address reached through a router has no interface of ours).
struct LinkPath: Equatable {
    var here: LinkMedium?
    var there: LinkMedium?

    /// Wi-Fi at either end makes the pointer lag; the fewer the better.
    var wifiEnds: Int { [here, there].filter { $0 == .wifi }.count }
    var usesWiFi: Bool { wifiEnds > 0 }
    var isEthernet: Bool { here == .ethernet && there == .ethernet }

    /// One line for the window and menu, nil when there is nothing certain to say.
    func summary(other: String) -> String? {
        switch (here, there) {
        case (.wifi, .wifi): return "Over Wi-Fi on both Macs"
        case (.wifi, _): return "Over Wi-Fi on this Mac"
        case (_, .wifi): return "Over Wi-Fi on \(other)"
        case (.ethernet, .ethernet): return "Over Ethernet"
        default: return nil
        }
    }

    static let wifiDetail = "The pointer can lag on Wi-Fi. KMctrl moves to Ethernet by itself once both Macs have it."
}

/// One of this Mac's LAN addresses, and what it runs over.
struct LANAddress: Equatable {
    var name: String            // interface, e.g. en9
    var ip: String
    var mask = "255.255.255.0"
    var medium: LinkMedium?

    /// For the log: "192.168.1.249 (ethernet)".
    var label: String { medium.map { "\(ip) (\($0.rawValue))" } ?? ip }

    /// Whether `host` is on this interface's own network, so it is reached without a router.
    func reaches(_ host: String) -> Bool {
        guard let a = Self.number(ip), let b = Self.number(host), let m = Self.number(mask), m != 0 else { return false }
        return a & m == b & m
    }

    static func number(_ ip: String) -> UInt32? {
        var a = in_addr()
        return inet_pton(AF_INET, ip, &a) == 1 ? UInt32(bigEndian: a.s_addr) : nil
    }
}

/// The one rule for choosing how to reach the other Mac: Ethernet before Wi-Fi, at both ends,
/// whatever order the addresses turned up in.
enum LinkRoute {
    /// The path a connection to `host` would take: the best of our interfaces on its network, and
    /// what the other Mac says that address is.
    static func expected(to host: String, media: [String: LinkMedium], local: [LANAddress]) -> LinkPath {
        let mine = local.filter { $0.reaches(host) }.map(\.medium)
        return LinkPath(here: mine.contains(.ethernet) ? .ethernet : (mine.contains(.wifi) ? .wifi : nil), there: media[host])
    }

    /// `hosts` in the order to dial them. Self-assigned addresses go last, then ones on a network
    /// we aren't on; within those Ethernet goes first and Wi-Fi last. Otherwise as found.
    static func dialOrder(_ hosts: [String], media: [String: LinkMedium], local: [LANAddress]) -> [String] {
        func rank(_ i: Int) -> (Int, Int, Int, Int) {
            let host = hosts[i], there: Int
            switch media[host] { case .ethernet: there = 0; case nil: there = 1; case .wifi: there = 2 }
            return (host.hasPrefix("169.254.") ? 1 : 0, local.contains { $0.reaches(host) } ? 0 : 1, there, i)
        }
        return hosts.indices.sorted { rank($0) < rank($1) }.map { hosts[$0] }
    }

    /// The hosts that would put fewer ends on Wi-Fi than `path` does. Both ends must be known:
    /// a guess isn't worth moving a working session for.
    static func better(than path: LinkPath, _ hosts: [String], media: [String: LinkMedium], local: [LANAddress]) -> [String] {
        dialOrder(hosts, media: media, local: local).filter {
            let e = expected(to: $0, media: media, local: local)
            return !$0.hasPrefix("169.254.") && e.here != nil && e.there != nil && e.wifiEnds < path.wifiEnds
        }
    }

    /// Our Ethernet interface on `host`'s network, when the system would go out over Wi-Fi from
    /// `natural` instead. Only ever swaps one LAN interface for another: a route through a VPN is
    /// left alone.
    static func wiredSource(insteadOf natural: String?, to host: String, among local: [LANAddress]) -> LANAddress? {
        guard let natural, local.contains(where: { $0.ip == natural && $0.medium == .wifi }) else { return nil }
        return local.first { $0.medium == .ethernet && $0.reaches(host) }
    }
}
