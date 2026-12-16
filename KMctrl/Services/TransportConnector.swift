import Foundation
import Network

/// Establishes an outbound `PeerLink`: finds the other Mac's address, opens a raw POSIX socket
/// to it (kernel routing, so it works with a VPN up, like `nc`) and runs the handshake. Control
/// frames are written synchronously to that socket, so it is the only transport.
@MainActor
final class TransportConnector {
    static let shared = TransportConnector()

    private let connectTimeout: TimeInterval = 6
    /// For an address with others still to try: a LAN answers in milliseconds.
    private let otherAddressTimeout: TimeInterval = 2
    /// The handshake on an address with others still to try. On a LAN it takes milliseconds;
    /// the last address gets the full 15 s (the other Mac may be showing a Keychain prompt).
    var otherHandshakeTimeout: TimeInterval = 4
    /// Opens the raw socket. Tests replace it to see which thread it runs on.
    var openSocket: @Sendable (String, UInt16, TimeInterval) throws -> POSIXByteStream = {
        try POSIXByteStream.connectPreferringEthernet(host: $0, port: $1, timeout: $2)
    }
    /// This Mac's LAN addresses, for choosing between the other Mac's. Tests replace it.
    var localAddresses: () -> [LANAddress] = LocalNetwork.lanInterfaces
    /// Finds where the peer listens, waiting up to the given seconds. Tests replace it.
    var lookup: @MainActor (NWEndpoint, TimeInterval) async -> PeerAddresses? = TransportConnector.addresses

    /// Connect + handshake to `peer`, returning a ready, authenticated link. `lookupLimit` is
    /// how long to wait for the peer's address. Each address is tried in turn until one both
    /// connects and completes the handshake: a Mac on Ethernet and Wi-Fi has been seen taking
    /// the connection on one and then passing no data.
    func connect(to peer: Peer, localName: String, lookupLimit: TimeInterval = 4) async throws -> PeerLink {
        let lookupStart = Date()
        let found = await lookup(peer.endpoint, lookupLimit)
        let lookupMs = Int(Date().timeIntervalSince(lookupStart) * 1000)
        guard let found, !found.hosts.isEmpty else {
            DebugLog.log("connect: no address for \(peer.name) after \(lookupMs) ms", .warn)
            throw LinkError.addressNotFound(peer.name)
        }
        let ordered = LinkRoute.dialOrder(found.hosts, media: found.media, local: localAddresses())
        let listed = ordered.map { h in found.media[h].map { "\(h) (\($0.rawValue))" } ?? h }
        DebugLog.log("connect: found \(peer.name) at \(listed.joined(separator: ", ")) port \(found.port) in \(lookupMs) ms")
        return try await dial(PeerAddresses(hosts: ordered, port: found.port, media: found.media), peer: peer, localName: localName)
    }

    /// A second link to `peer` with fewer ends on Wi-Fi than `path`, or nil if there's no way to
    /// have one now. Throws when there should be but it couldn't be opened.
    func connectBetter(than path: LinkPath, to peer: Peer, localName: String) async throws -> PeerLink? {
        guard let found = await lookup(peer.endpoint, 4) else { return nil }
        let better = LinkRoute.better(than: path, found.hosts, media: found.media, local: localAddresses())
        guard !better.isEmpty else { return nil }
        DebugLog.log("connect: a better way to \(peer.name) than Wi-Fi turned up — trying \(better.joined(separator: ", "))")
        return try await dial(PeerAddresses(hosts: better, port: found.port), peer: peer, localName: localName)
    }

    /// Try each address in turn until one connects and completes the handshake.
    private func dial(_ found: PeerAddresses, peer: Peer, localName: String) async throws -> PeerLink {
        let open = openSocket
        var lastError: Error?
        for (i, host) in found.hosts.enumerated() {
            let isLast = i == found.hosts.count - 1
            let timeout = isLast ? connectTimeout : otherAddressTimeout
            // Off the main thread: a Mac that doesn't answer holds this for the whole timeout,
            // and reconnecting repeats it, with Disconnect the only way out.
            guard let stream = try? await Task.detached(priority: .userInitiated, operation: {
                try open(host, found.port, timeout)
            }).value else { continue }
            let link = PeerLink(stream: stream)
            do {
                try await link.start()
                try await link.handshake(localName: localName, timeout: isLast ? 15 : otherHandshakeTimeout)   // validates the path end-to-end
                return link
            } catch {
                DebugLog.log("connect: \(host):\(found.port) failed — \(error.localizedDescription)", .warn)
                link.cancel()
                lastError = error
            }
        }
        throw lastError ?? LinkError.unreachable(peer.name, found.hosts)
    }

    /// Resolve a peer's endpoint to a display "host:port" string (Bonjour → IP).
    func resolveAddress(of peer: Peer) async -> String? {
        guard let r = await lookup(peer.endpoint, 4),
              let host = LinkRoute.dialOrder(r.hosts, media: r.media, local: localAddresses()).first else { return nil }
        return "\(host):\(r.port)"
    }

    // MARK: - Bonjour / endpoint resolution

    /// Manual endpoints already carry host:port. Bonjour services are looked up from their
    /// mDNS records, without connecting to the other Mac.
    private static func addresses(of endpoint: NWEndpoint, limit: TimeInterval) async -> PeerAddresses? {
        switch endpoint {
        case let .hostPort(host, port):
            return PeerAddresses(hosts: [hostString(host)], port: port.rawValue)
        case let .service(name, type, domain, _):
            return await BonjourResolver.resolve(name: name, type: type, domain: domain, limit: limit)
        default:
            return nil
        }
    }

    private static func hostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let a): return "\(a)".components(separatedBy: "%").first ?? "\(a)"
        case .ipv6(let a): return "\(a)".components(separatedBy: "%").first ?? "\(a)"
        case .name(let n, _): return n
        @unknown default: return "\(host)"
        }
    }
}
