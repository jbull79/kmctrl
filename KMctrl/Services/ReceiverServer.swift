import Foundation
import Network
import Darwin

/// Always-on listener that advertises this device over Bonjour and hands off each
/// incoming connection. It accepts over a raw POSIX socket (kernel routing, so replies
/// go out the physical LAN interface even when a VPN is up — like `nc`), and advertises
/// the service with `NetService`. Control replies are written synchronously to that socket, so
/// there is no other listener.
@MainActor
final class ReceiverServer: ObservableObject {
    @Published var isRunning = false
    @Published var lastError: String?

    private let serviceType = "_kmctrl._tcp"

    // POSIX path: one listening socket per LAN address.
    private var listenFDs: [Int32] = []
    private var advertiser: NetService?
    /// Bound on concurrent inbound connections (anti-DoS); shared with the accept thread.
    private let inbound = InboundLimiter(maximum: 24)

    /// Called (on the main actor) for every new inbound connection.
    var onIncoming: ((PeerLink) -> Void)?

    func start(serviceName: String, port: UInt16) {
        stop()
        guard startPOSIX(serviceName: serviceName, port: port) else {
            DebugLog.log("listener: couldn't listen on port \(port)", .error)
            lastError = "Couldn’t listen on port \(port). Another app may be using it; pick another port in Settings."
            return
        }
    }

    func stop() {
        for fd in listenFDs { shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        listenFDs = []
        advertiser?.stop(); advertiser = nil
        isRunning = false
    }

    // MARK: - POSIX listener

    /// Listens on every LAN address (Ethernet and Wi-Fi when both are up), never on a VPN or
    /// tunnel. A Mac on both has been seen unreachable on one, and the other Mac then needs
    /// the second. With no LAN address it listens on all addresses.
    private func startPOSIX(serviceName: String, port: UInt16) -> Bool {
        let addresses = LocalNetwork.ipv4Addresses()
        var actualPort = port
        var bound: [String] = []
        for ip in addresses.isEmpty ? [nil] : addresses.map(Optional.some) {
            // The first socket may have taken a port chosen by the system (port 0); the rest
            // follow it so the advertised port reaches all of them.
            guard let (fd, p) = Self.listen(on: ip, port: actualPort) else { continue }
            actualPort = p
            listenFDs.append(fd)
            bound.append(ip ?? "any address")
            startAccepting(fd, on: ip ?? "any address")
        }
        guard !listenFDs.isEmpty else { return false }
        isRunning = true
        lastError = nil
        DebugLog.log("listener: POSIX ready on port \(actualPort) as '\(serviceName)', on \(bound.joined(separator: ", "))")

        // Advertise over Bonjour (NetService just publishes the record; it doesn't own the socket).
        let service = NetService(domain: "", type: "\(serviceType).", name: serviceName, port: Int32(actualPort))
        // Bonjour hands out every address; name the best one so the other Mac dials it first.
        if let first = addresses.first, bound.contains(first) {
            service.setTXTRecord(NetService.data(fromTXTRecord: [BonjourResolver.listenAddressKey: Data(first.utf8)]))
        }
        service.publish()
        advertiser = service
        return true
    }

    /// A listening socket on `ip` (nil = every address) and the port it got.
    private static func listen(on ip: String?, port: UInt16) -> (Int32, UInt16)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if let ip {
            guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { Darwin.close(fd); return nil }
            DebugLog.log("listener: binding to LAN address \(ip)")
        } else {
            addr.sin_addr.s_addr = INADDR_ANY
        }
        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0, Darwin.listen(fd, 16) == 0 else {
            DebugLog.log("listener: POSIX bind/listen on \(ip ?? "any address") errno=\(errno)", .warn)
            Darwin.close(fd); return nil
        }
        // Read back the actual port (covers port 0 = any).
        var boundAddr = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let actual: UInt16 = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        } == 0 ? boundAddr.sin_port.bigEndian : port
        return (fd, actual)
    }

    /// Accept loop on its own queue, one per socket. Capture the fd by value — never touch
    /// main-actor state from this thread, or Swift's exclusivity enforcement traps and the
    /// app crashes. The loop ends when stop() closes the socket and accept() returns an error.
    private func startAccepting(_ fd: Int32, on local: String) {
        let limiter = inbound
        DispatchQueue(label: "kmctrl.accept.\(local)").async { [weak self] in
            while true {
                var peer = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) }
                }
                if clientFD < 0 { break }
                // Drop new connections past the concurrency cap (anti-DoS).
                guard limiter.tryAcquire() else {
                    Darwin.close(clientFD)
                    DebugLog.log("listener: inbound connection dropped (at capacity)", .warn)
                    continue
                }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                let from = inet_ntop(AF_INET, &peer.sin_addr, &buf, socklen_t(buf.count)) != nil ? String(cString: buf) : "?"
                let stream = POSIXByteStream(fd: clientFD)
                stream.setOnClose { limiter.release() }   // free the slot when the link ends
                Task { @MainActor in
                    guard let self else { stream.close(); return }
                    DebugLog.log("listener: incoming POSIX connection from \(from) on \(local)")
                    self.onIncoming?(PeerLink(stream: stream))
                }
            }
        }
    }
}
