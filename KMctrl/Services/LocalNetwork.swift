import Foundation
import Network

enum LocalNetwork {
    /// IPv4 addresses on real (non-virtual) interfaces, in preference order.
    private static func ipv4Candidates() -> [LANAddress] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0 else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        let order = SystemInterfaceOrder.shared
        let media = order.media
        var candidates: [LANAddress] = []
        var cursor = ifaddrPtr
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard let sa = ptr.pointee.ifa_addr,
                  (flags & IFF_UP) == IFF_UP,
                  (flags & IFF_LOOPBACK) == 0,
                  sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            func text(_ sa: UnsafePointer<sockaddr>) -> String? {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                return getnameinfo(sa, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0 ? String(cString: host) : nil
            }
            guard let ip = text(sa), !isTunnelOrVirtual(name: name, ip: ip) else { continue }
            var found = LANAddress(name: name, ip: ip, medium: media[name])
            if let m = ptr.pointee.ifa_netmask {
                let bits = UnsafeRawPointer(m).loadUnaligned(fromByteOffset: 4, as: in_addr.self)
                found.mask = String(cString: inet_ntoa(bits))
            }
            candidates.append(found)
        }
        let ranked = ranked(candidates.map { ($0.name, $0.ip) }, systemOrder: order.current, media: media)
        return ranked.compactMap { r in candidates.first { $0.name == r.name && $0.ip == r.ip } }
    }

    /// Interfaces that are never the LAN: Apple's peer-to-peer links and VPN tunnels (utun
    /// covers NordVPN, WireGuard and Tailscale; ipsec/ppp cover IKEv2/L2TP), plus any address
    /// in 100.64.0.0/10 — the range Tailscale hands out — whatever the interface is called.
    static func isTunnelOrVirtual(name: String, ip: String) -> Bool {
        if ["awdl", "llw", "utun", "ipsec", "ppp"].contains(where: { name.hasPrefix($0) }) { return true }
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }

    /// Ethernet before Wi-Fi, whatever the system prefers; otherwise the way macOS ranks its
    /// interfaces (`scutil --nwi`: service order). Interfaces the system hasn't ranked yet fall
    /// back to en0 first, then other en*, then the rest.
    static func ranked(_ candidates: [(name: String, ip: String)], systemOrder: [String],
                       media: [String: LinkMedium] = [:]) -> [(name: String, ip: String)] {
        func kind(_ n: String) -> Int {
            switch media[n] { case .ethernet: return 0; case nil: return 1; case .wifi: return 2 }
        }
        func position(_ n: String) -> Int { systemOrder.firstIndex(of: n) ?? Int.max }
        func fallback(_ n: String) -> Int { n == "en0" ? 0 : (n.hasPrefix("en") ? 1 : 2) }
        return candidates.sorted {
            (kind($0.name), position($0.name), fallback($0.name), $0.name)
                < (kind($1.name), position($1.name), fallback($1.name), $1.name)
        }
    }

    /// Start following the system's interface ranking now, so the first address lookup at
    /// launch already prefers the interface macOS prefers.
    static func startTrackingInterfaceOrder() { _ = SystemInterfaceOrder.shared }

    /// Best-guess local IPv4 address, e.g. "192.168.1.42": the highest-ranked physical
    /// interface, skipping loopback, peer-to-peer links and VPN /
    /// Tailscale tunnels. Returns nil if offline.
    static func ipv4Address() -> String? { ipv4Candidates().first?.ip }

    /// Every LAN IPv4 address, best first. The listener takes each, so a Mac on Ethernet and
    /// Wi-Fi at once can be reached on either. Never a VPN or tunnel (see `isTunnelOrVirtual`),
    /// a virtual machine's network or Internet Sharing's (see `isLANInterface`).
    static func ipv4Addresses() -> [String] { lanInterfaces().map(\.ip) }

    /// The same addresses with the interface each is on and what it runs over.
    static func lanInterfaces() -> [LANAddress] {
        let all = ipv4Candidates().filter { isLANInterface($0.name) }
        return lanAddresses(all.map { ($0.name, $0.ip) }).compactMap { ip in all.first { $0.ip == ip } }
    }

    /// What our end of a link runs over, from its address. Nil for one that isn't on the LAN.
    static func medium(of ip: String) -> LinkMedium? { lanInterfaces().first { $0.ip == ip }?.medium }

    /// The address the system would connect to `host` from. A UDP socket is only pointed at it,
    /// which picks the route; nothing is sent.
    static func naturalSource(toward host: String) -> String? {
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = UInt16(9).bigEndian
        guard inet_pton(AF_INET, host, &to.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return ok == 0 ? POSIXByteStream.localAddress(of: fd) : nil
    }

    /// LAN interfaces only, without repeats, and self-assigned (169.254/16) addresses last:
    /// Macs cabled straight together have only those, and the other Mac dials them last.
    static func lanAddresses(_ candidates: [(name: String, ip: String)]) -> [String] {
        var lan: [String] = [], selfAssigned: [String] = []
        for c in candidates where isLANInterface(c.name) && !lan.contains(c.ip) && !selfAssigned.contains(c.ip) {
            if c.ip.hasPrefix("169.254.") { selfAssigned.append(c.ip) } else { lan.append(c.ip) }
        }
        return lan + selfAssigned
    }

    /// Ethernet and Wi-Fi, built in or on an adapter, are en*; a Thunderbolt cable between
    /// Macs is bridge0. Internet Sharing and virtual machines add bridge100 and up, vmnet,
    /// vnic, vboxnet and ap*, which lead to whatever runs there, not to the other Mac.
    static func isLANInterface(_ name: String) -> Bool { name.hasPrefix("en") || name == "bridge0" }
}

/// The system's interface ranking (what `scutil --nwi` shows) and which interfaces are Wi-Fi,
/// kept current by a path monitor so the synchronous address lookup can follow them.
private final class SystemInterfaceOrder: @unchecked Sendable {
    static let shared = SystemInterfaceOrder()
    private let lock = NSLock()
    private var names: [String] = []
    private var kinds: [String: LinkMedium] = [:]
    private let monitor = NWPathMonitor()
    /// The first update takes milliseconds. The listener announces which address is Ethernet
    /// right after launch, so it is worth waiting for, briefly.
    private static let firstUpdateLimit = 0.5

    private init() {
        let first = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { [weak self] path in
            let found = path.availableInterfaces
            if let self {
                self.lock.lock()
                self.names = found.map(\.name)
                // Kept once seen: an interface that drops off the list hasn't changed what it is.
                for i in found {
                    if i.type == .wifi { self.kinds[i.name] = .wifi }
                    if i.type == .wiredEthernet { self.kinds[i.name] = .ethernet }
                }
                self.lock.unlock()
            }
            first.signal()
        }
        monitor.start(queue: DispatchQueue(label: "kmctrl.interface-order", qos: .userInitiated))
        _ = first.wait(timeout: .now() + Self.firstUpdateLimit)
    }

    /// What each interface runs over. bridge0 is a Thunderbolt cable.
    var media: [String: LinkMedium] {
        lock.lock(); defer { lock.unlock() }
        return kinds.merging(["bridge0": .ethernet]) { _, wired in wired }
    }

    var current: [String] { lock.lock(); defer { lock.unlock() }; return names }
}

