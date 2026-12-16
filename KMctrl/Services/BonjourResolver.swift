import Foundation

/// Where a Mac found over Bonjour is listening: its IPv4 addresses, best first, and the port.
struct PeerAddresses: Equatable {
    var hosts: [String]
    var port: UInt16
    /// Which of them are Ethernet and which Wi-Fi, as far as the other Mac says.
    var media: [String: LinkMedium] = [:]
}

/// Looks up a Bonjour service's addresses from its mDNS records alone. The old lookup opened a
/// real TCP connection to the other Mac to read the address off it, and the other Mac logged
/// every one as a connection that failed.
///
/// NetService runs on the main run loop; `resolve` starts it there and every callback comes
/// back there, which is what makes the unchecked Sendable safe.
final class BonjourResolver: NSObject, NetServiceDelegate, @unchecked Sendable {
    /// TXT key: the address to try first. All that versions before 1.1.2 announce or read.
    static let listenAddressKey = "ip"
    /// TXT keys: the listening addresses on Ethernet and on Wi-Fi, separated by commas.
    static let ethernetKey = "eth", wifiKey = "wifi"
    /// The most addresses announced, or believed, under one key.
    static let maxAnnounced = 8
    /// After the first IPv4 address, how long to wait for the rest: a Mac on Ethernet and
    /// Wi-Fi has one address on each, and only one of them is listening.
    static let settle: TimeInterval = 0.3

    private let service: NetService
    private var continuation: CheckedContinuation<PeerAddresses?, Never>?
    private var timer: DispatchWorkItem?
    private var settling = false

    private init(name: String, type: String, domain: String) {
        service = NetService(domain: domain.isEmpty ? "local." : domain,
                             type: type.hasSuffix(".") ? type : type + ".", name: name)
    }

    /// The service's IPv4 addresses, or nil if none turned up within `limit` seconds.
    @MainActor
    static func resolve(name: String, type: String, domain: String, limit: TimeInterval) async -> PeerAddresses? {
        let r = BonjourResolver(name: name, type: type, domain: domain)
        return await withCheckedContinuation { r.start(limit: limit, continuation: $0) }
    }

    @MainActor
    private func start(limit: TimeInterval, continuation c: CheckedContinuation<PeerAddresses?, Never>) {
        continuation = c
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: max(limit, 0.1))
        // NetService's own timeout can run late; this keeps the limit.
        let t = DispatchWorkItem { [self] in finish() }
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + max(limit, 0.1), execute: t)
    }

    /// Called as addresses turn up. IPv6 can come first; once an IPv4 one is in, give the rest
    /// a moment to arrive.
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard !settling, !Self.ipv4Hosts(sender.addresses ?? []).isEmpty else { return }
        settling = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [self] in finish() }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        DebugLog.log("connect: address lookup for \(sender.name) failed — \(errorDict)", .warn)
        finish()
    }

    func netServiceDidStop(_ sender: NetService) { finish() }

    private func finish() {
        guard let c = continuation else { return }
        continuation = nil
        timer?.cancel(); timer = nil
        let record = service.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        let found = Self.ipv4Hosts(service.addresses ?? [])
        let port = service.port
        service.delegate = nil
        service.stop()
        service.remove(from: .main, forMode: .common)
        c.resume(returning: found.isEmpty || !(1...65535).contains(port) ? nil
                 : Self.addresses(found: found, record: record, port: UInt16(port)))
    }

    /// What a listener on `addresses` (best first) announces.
    static func record(for addresses: [LANAddress]) -> [String: Data] {
        func list(_ medium: LinkMedium) -> Data? {
            let ips = addresses.filter { $0.medium == medium }.prefix(maxAnnounced).map(\.ip)
            return ips.isEmpty ? nil : Data(ips.joined(separator: ",").utf8)
        }
        var out: [String: Data] = [:]
        out[listenAddressKey] = addresses.first.map { Data($0.ip.utf8) }
        out[ethernetKey] = list(.ethernet)
        out[wifiKey] = list(.wifi)
        return out
    }

    /// The addresses Bonjour found plus the announced ones it hadn't listed yet.
    static func addresses(found: [String], record: [String: Data], port: UInt16) -> PeerAddresses {
        func list(_ key: String) -> [String] {
            let text = record[key].map { String(decoding: $0, as: UTF8.self) } ?? ""
            return text.split(separator: ",").prefix(maxAnnounced).map(String.init)
        }
        var out = PeerAddresses(hosts: found, port: port)
        for (key, medium) in [(wifiKey, LinkMedium.wifi), (ethernetKey, .ethernet)] {
            for ip in list(key).reversed() {
                out.hosts = listeningFirst(out.hosts, listening: ip)
                if out.hosts.contains(ip) { out.media[ip] = medium }
            }
        }
        out.hosts = listeningFirst(out.hosts, listening: list(listenAddressKey).first)
        return out
    }

    /// The address the other Mac says it listens on goes first: its Ethernet one when it has
    /// both. Bonjour hands addresses over one network at a time, so the lookup can end with only
    /// the Wi-Fi one; the address named in the record is then added. The record isn't
    /// authenticated, so only an address on the same network as one that was found counts.
    static func listeningFirst(_ hosts: [String], listening: String?) -> [String] {
        guard let listening else { return hosts }
        if let i = hosts.firstIndex(of: listening) {
            var out = hosts
            out.insert(out.remove(at: i), at: 0)
            return out
        }
        guard let network = network(of: listening), hosts.contains(where: { Self.network(of: $0) == network }) else { return hosts }
        return [listening] + hosts
    }

    /// The first three bytes of an IPv4 address (its /24), or nil if it isn't one.
    private static func network(of ip: String) -> [UInt8]? {
        var a = in_addr()
        guard inet_pton(AF_INET, ip, &a) == 1 else { return nil }
        return withUnsafeBytes(of: &a) { Array($0.prefix(3)) }
    }

    /// IPv4 addresses from NetService's sockaddr list, in order and without repeats, with
    /// self-assigned (169.254/16) ones last and loopback left out: that would be this Mac. The
    /// listener takes IPv4 only, on its LAN addresses.
    static func ipv4Hosts(_ addresses: [Data]) -> [String] {
        var lan: [String] = [], selfAssigned: [String] = []
        for data in addresses where data.count >= MemoryLayout<sockaddr_in>.size {
            var sa = sockaddr_in()
            _ = withUnsafeMutableBytes(of: &sa) { data.prefix(MemoryLayout<sockaddr_in>.size).copyBytes(to: $0) }
            guard sa.sin_family == sa_family_t(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sa.sin_addr, &buf, socklen_t(buf.count)) != nil else { continue }
            let ip = String(cString: buf)
            if ip.hasPrefix("127.") || lan.contains(ip) || selfAssigned.contains(ip) { continue }
            if ip.hasPrefix("169.254.") { selfAssigned.append(ip) } else { lan.append(ip) }
        }
        return lan + selfAssigned
    }
}
