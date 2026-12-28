import XCTest
import CryptoKit
import CoreMedia
import VideoToolbox
@testable import KMctrl

final class WindowWireTests: XCTestCase {
    func testKeyframeHeaderRoundTrips() throws {
        let h = VideoFrameHeader(keyframe: true, number: 70_000, sourceMicros: 4_321, pixelWidth: 3024, pixelHeight: 1964,
                                 pointWidth: 1512, pointHeight: 982, parameterSets: [Data([0x67, 1, 2, 3]), Data([0x68, 9])])
        let picture = Data((0..<500).map { UInt8($0 % 251) })
        let (back, pic) = try XCTUnwrap(VideoFrameHeader.decode(h.encoded(picture: picture)))
        XCTAssertEqual(back, h)
        XCTAssertEqual(pic, picture)
    }

    func testDeltaFrameCarriesNoParameterSets() throws {
        let h = VideoFrameHeader(keyframe: false, number: 2, sourceMicros: 0, pixelWidth: 2, pixelHeight: 2,
                                 pointWidth: 1, pointHeight: 1, parameterSets: [Data([1])])
        let (back, _) = try XCTUnwrap(VideoFrameHeader.decode(h.encoded(picture: Data([0, 0, 0, 1, 0x41]))))
        XCTAssertFalse(back.keyframe)
        XCTAssertTrue(back.parameterSets.isEmpty)
    }

    func testMalformedFramesAreRefused() {
        let good = VideoFrameHeader(keyframe: true, number: 1, sourceMicros: 1, pixelWidth: 4, pixelHeight: 4,
                                    pointWidth: 2, pointHeight: 2, parameterSets: [Data([1]), Data([2])]).encoded(picture: Data([7]))
        for cut in 1..<good.count { XCTAssertNil(VideoFrameHeader.decode(good.prefix(cut)), "cut at \(cut)") }
        var wrongTag = good; wrongTag[0] = WindowWire.json
        XCTAssertNil(VideoFrameHeader.decode(wrongTag))
        let noSets = VideoFrameHeader(keyframe: true, number: 1, sourceMicros: 1, pixelWidth: 4, pixelHeight: 4,
                                      pointWidth: 2, pointHeight: 2).encoded(picture: Data([7]))
        XCTAssertNil(VideoFrameHeader.decode(noSets), "a keyframe without parameter sets can't be decoded")
        let zeroSize = VideoFrameHeader(keyframe: false, number: 1, sourceMicros: 1, pixelWidth: 0, pixelHeight: 4,
                                        pointWidth: 2, pointHeight: 2).encoded(picture: Data([7]))
        XCTAssertNil(VideoFrameHeader.decode(zeroSize))
    }

    func testMessagesAndHelloRoundTrip() throws {
        let m = WindowMessage(kind: .input, input: WindowInput(kind: .down, x: 0.25, y: 0.5, button: 1, clicks: 2))
        XCTAssertEqual(try JSONDecoder().decode(WindowMessage.self, from: JSONEncoder().encode(m)), m)
        let hello = try JSONDecoder().decode(SessionHello.self, from: JSONEncoder().encode(SessionHello(kind: .window, version: 1)))
        XCTAssertEqual(hello.kind, .window)
    }
}

final class WindowGeometryTests: XCTestCase {
    let window = CGRect(x: -1200, y: 300, width: 800, height: 600)   // on a display left of the main one

    func testFractionsLandInsideTheWindow() {
        XCTAssertEqual(WindowGeometry.sourcePoint(x: 0, y: 0, in: window), CGPoint(x: -1200, y: 300))
        XCTAssertEqual(WindowGeometry.sourcePoint(x: 0.5, y: 0.5, in: window), CGPoint(x: -800, y: 600))
        let corner = WindowGeometry.sourcePoint(x: 1, y: 1, in: window)
        XCTAssertTrue(window.contains(corner), "the far corner stays inside, not one pixel past it")
        XCTAssertEqual(WindowGeometry.sourcePoint(x: -3, y: 9, in: window), WindowGeometry.sourcePoint(x: 0, y: 1, in: window))
    }

    func testLetterboxedPictureMapsBackToFractions() throws {
        // A 2:1 picture in a square view: bars above and below.
        let r = WindowGeometry.fittedRect(picture: CGSize(width: 200, height: 100), in: CGSize(width: 400, height: 400))
        XCTAssertEqual(r, CGRect(x: 0, y: 100, width: 400, height: 200))
        let f = try XCTUnwrap(WindowGeometry.fraction(of: CGPoint(x: 100, y: 150), picture: CGSize(width: 200, height: 100), view: CGSize(width: 400, height: 400)))
        XCTAssertEqual(f.x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(f.y, 0.25, accuracy: 1e-9)
        XCTAssertNil(WindowGeometry.fraction(of: CGPoint(x: 100, y: 50), picture: CGSize(width: 200, height: 100), view: CGSize(width: 400, height: 400)),
                     "a click on the bar isn't a click in the window")
    }

    func testCaptureSizeIsEvenAndWithinH264() {
        let normal = WindowGeometry.capturePixels(points: CGSize(width: 1201, height: 801), scale: 2)
        XCTAssertEqual(normal.width, 2402); XCTAssertEqual(normal.height, 1602)
        let huge = WindowGeometry.capturePixels(points: CGSize(width: 3008, height: 1692), scale: 2)   // 6K display, full screen
        XCTAssertLessThanOrEqual(huge.width, 4096)
        XCTAssertLessThanOrEqual(huge.width * huge.height, 4096 * 2304)
        XCTAssertEqual(huge.width % 2, 0); XCTAssertEqual(huge.height % 2, 0)
        XCTAssertEqual(Double(huge.width) / Double(huge.height), 3008.0 / 1692.0, accuracy: 0.01)
    }
}

final class WindowPolicyTests: XCTestCase {
    func testQueueDropsUntilAKeyframeAfterItOverflows() {
        var p = FrameQueuePolicy(limit: 2)
        XCTAssertEqual(p.admit(keyframe: true, queued: 0), .send)
        XCTAssertEqual(p.admit(keyframe: false, queued: 1), .send)
        XCTAssertEqual(p.admit(keyframe: false, queued: 2), .dropAndAskForKeyframe)
        XCTAssertEqual(p.admit(keyframe: false, queued: 0), .drop, "a frame after a dropped one can't be decoded")
        XCTAssertEqual(p.admit(keyframe: true, queued: 2), .sendAndClearQueue)
        XCTAssertEqual(p.admit(keyframe: false, queued: 1), .send)
    }

    func testOnlyOrdinaryAppWindowsAreOffered() {
        func c(_ id: UInt32, _ app: String, _ bundle: String?, _ title: String, layer: Int = 0, on: Bool = true, w: Double = 800, h: Double = 600) -> WindowCandidate {
            WindowCandidate(id: id, app: app, bundleID: bundle, title: title, layer: layer, onScreen: on, width: w, height: h)
        }
        let offered = WindowOffer.offered([
            c(1, "Safari", "com.apple.Safari", "Apple"),
            c(2, "KMctrl", "com.kmctrl.KMctrl", "KMctrl"),
            c(3, "1Password", "com.1password.1password", "Vault"),
            c(4, "Dock", "com.apple.dock", "", layer: 20),
            c(5, "Notes", "com.apple.Notes", "Shopping", on: false),
            c(6, "Tiny", "x.tiny", "Badge", w: 60, h: 40),
            c(7, "Helper", "x.helper", "", w: 300, h: 200),
            c(8, "Code", "com.microsoft.VSCode", ""),
            c(9, "Safari", "com.apple.Safari", "Above"),
        ], ownBundleID: "com.kmctrl.KMctrl")
        XCTAssertEqual(offered.map(\.id), [8, 9, 1], "by app, then title; own, password manager, Dock, hidden, tiny and helper windows left out")
    }

    func testHostileInputIsTamed() {
        XCTAssertNil(WindowInput(kind: .move, x: .nan).sanitized())
        XCTAssertNil(WindowInput(kind: .keyDown, keyCode: 500).sanitized())
        let i = WindowInput(kind: .down, x: 7, y: -2, button: 9, clicks: 50, scrollY: 1e9,
                            chars: String(repeating: "a", count: 100)).sanitized()
        XCTAssertEqual(i?.x, 1); XCTAssertEqual(i?.y, 0); XCTAssertEqual(i?.button, 2); XCTAssertEqual(i?.clicks, 3)
        XCTAssertEqual(i?.scrollY, 10_000); XCTAssertEqual(i?.chars?.count, 16)
    }

    func testViewerFlagsAreLimitedToModifiers() {
        let all = WindowInputScope.flags(.max)
        XCTAssertTrue(all.contains([.maskCommand, .maskShift, .maskAlternate, .maskControl]))
        XCTAssertEqual(all.rawValue & ~WindowInputScope.modifiers.rawValue, 0, "nothing but modifier bits survives")
        XCTAssertEqual(WindowInputScope.flags(0), [])
    }

    func testClicksReachOnlyTheSharedApp() {
        let shared: pid_t = 42, other: pid_t = 7
        let windows = [
            ScreenWindow(pid: 1, bounds: CGRect(x: 0, y: 0, width: 2000, height: 30), layer: 25, alpha: 1, owner: "Window Server"),
            ScreenWindow(pid: 9, bounds: CGRect(x: 0, y: 0, width: 2000, height: 2000), layer: 1000, alpha: 0, owner: "Overlay"),
            ScreenWindow(pid: other, bounds: CGRect(x: 500, y: 500, width: 200, height: 200), layer: 0, alpha: 1, owner: "Notes"),
            ScreenWindow(pid: shared, bounds: CGRect(x: 100, y: 100, width: 800, height: 600), layer: 0, alpha: 1, owner: "Safari"),
        ]
        XCTAssertEqual(WindowInputScope.owner(at: CGPoint(x: 200, y: 200), in: windows), shared)
        XCTAssertEqual(WindowInputScope.owner(at: CGPoint(x: 600, y: 600), in: windows), other, "a covering window of another app wins")
        XCTAssertEqual(WindowInputScope.owner(at: CGPoint(x: 200, y: 10), in: windows), nil,
                       "system overlays and invisible windows are looked through")
    }

    func testBitrateBacksOffAndRecovers() {
        var g = BitrateGovernor(ceiling: 30_000_000, floor: 3_000_000, now: 0)
        XCTAssertEqual(g.congested(now: 1), 22_500_000)
        XCTAssertNil(g.calm(now: 3), "too soon after trouble")
        XCTAssertEqual(g.calm(now: 6.5), 24_750_000)
        for t in 0..<20 { _ = g.congested(now: 10 + Double(t)) }
        XCTAssertEqual(g.current, 3_000_000)
        XCTAssertNil(g.congested(now: 40), "already at the floor")
        for t in 0..<200 { _ = g.calm(now: 50 + Double(t) * 5) }
        XCTAssertEqual(g.current, 30_000_000)
    }

    func testStatsLine() {
        var s = StreamStats(now: 0)
        for _ in 0..<60 { s.record(bytes: 25_000, sourceMicros: 9_000) }
        XCTAssertNil(s.sample(now: 0.5))
        let r = s.sample(now: 1)
        XCTAssertEqual(r?.fps, 60)
        XCTAssertEqual(r?.mbps ?? 0, 12, accuracy: 0.01)
        XCTAssertEqual(StreamStats.subtitle(fps: 60, mbps: 12, sourceMs: 9, rttMs: 2), "60 fps · 12.0 Mbps · about 10 ms")
    }
}

/// The real pipeline minus the screen: hardware encode, the wire format, and hardware decode.
final class WindowPipelineTests: XCTestCase {
    func testEncodedFramesSurviveTheWireAndDecode() throws {
        let (w, h) = (1280, 720)
        let encoder: WindowEncoder
        do { encoder = try WindowEncoder(width: w, height: h, fps: 60, bitrate: 20_000_000) }
        catch { throw XCTSkip("no hardware H.264 encoder here") }
        let lock = NSLock()
        var frames: [EncodedFrame] = []
        var latencies: [Double] = []
        let done = expectation(description: "frames")
        let total = 30
        encoder.onFrame = { f in
            lock.lock(); frames.append(f); latencies.append(Double(HostClock.nowNs() - f.capturedNs) / 1e6)
            let n = frames.count; lock.unlock()
            if n == total { done.fulfill() }
        }
        for i in 0..<total {
            encoder.encode(try Self.pixels(w, h, shift: i * 7), capturedNs: HostClock.nowNs())
            Thread.sleep(forTimeInterval: 1.0 / 60)
        }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(frames[0].keyframe, "a new stream starts with a keyframe")
        XCTAssertGreaterThanOrEqual(frames[0].parameterSets.count, 2)
        XCTAssertFalse(frames[1].keyframe, "and then sends only changes")

        let builder = VideoSampleBuilder()
        var decoder: VTDecompressionSession?
        var decoded = 0
        for (n, f) in frames.enumerated() {
            let header = VideoFrameHeader(keyframe: f.keyframe, number: UInt32(n), sourceMicros: 0,
                                          pixelWidth: UInt16(f.width), pixelHeight: UInt16(f.height),
                                          pointWidth: 640, pointHeight: 360, parameterSets: f.parameterSets)
            let (back, picture) = try XCTUnwrap(VideoFrameHeader.decode(header.encoded(picture: f.picture)))
            let sample = try XCTUnwrap(builder.sample(header: back, picture: picture))
            if decoder == nil {
                XCTAssertEqual(VTDecompressionSessionCreate(allocator: nil, formatDescription: try XCTUnwrap(builder.format),
                                                            decoderSpecification: nil, imageBufferAttributes: nil,
                                                            outputCallback: nil, decompressionSessionOut: &decoder), noErr)
            }
            var ok = false
            let status = VTDecompressionSessionDecodeFrame(try XCTUnwrap(decoder), sampleBuffer: sample, flags: [],
                                                           infoFlagsOut: nil) { status, _, image, _, _ in
                ok = status == noErr && image.map { CVPixelBufferGetWidth($0) == w && CVPixelBufferGetHeight($0) == h } == true
            }
            XCTAssertEqual(status, noErr)
            VTDecompressionSessionWaitForAsynchronousFrames(try XCTUnwrap(decoder))
            if ok { decoded += 1 }
        }
        XCTAssertEqual(decoded, total, "every frame decodes, in order")
        let sorted = latencies.sorted()
        print("window pipeline: \(w)×\(h) hardware encode, median \(String(format: "%.1f", sorted[sorted.count / 2])) ms, worst \(String(format: "%.1f", sorted.last ?? 0)) ms, \(frames.reduce(0) { $0 + $1.picture.count } / total) bytes per frame")
    }

    /// An NV12 IOSurface frame like ScreenCaptureKit's, with a moving pattern.
    static func pixels(_ w: Int, _ h: Int, shift: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pb) == kCVReturnSuccess,
              let pb else { throw XCTSkip("no pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for r in 0..<h { for c in 0..<w { y[r * yRow + c] = UInt8(truncatingIfNeeded: (c + shift) ^ r) } }
        let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for r in 0..<(h / 2) { for c in 0..<w { uv[r * uvRow + c] = 128 } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }
}

/// The send queue over a real socket: in order, and dropping rather than piling up.
final class FrameSenderTests: XCTestCase {
    private func linkPair() async throws -> (PeerLink, PeerLink) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let a = PeerLink(stream: POSIXByteStream(fd: fds[0])), b = PeerLink(stream: POSIXByteStream(fd: fds[1]))
        async let x: Void = a.handshake(localName: "Home", identity: Curve25519.Signing.PrivateKey())
        async let y: Void = b.handshake(localName: "Work", identity: Curve25519.Signing.PrivateKey())
        _ = try await (x, y)
        b.stream.setReadTimeout(5)   // a missing frame fails the test instead of hanging it
        return (a, b)
    }

    private func frame(_ key: Bool, size: Int = 64) -> EncodedFrame {
        EncodedFrame(width: 16, height: 16, picture: Data(repeating: key ? 1 : 2, count: size), keyframe: key,
                     parameterSets: key ? [Data([0x67]), Data([0x68])] : [], capturedNs: HostClock.nowNs())
    }

    func testFramesArriveInOrderWithTheirSizes() async throws {
        let (source, viewer) = try await linkPair()
        let sender = FrameSender(link: source)
        sender.setPointSize(CGSize(width: 8, height: 8))
        var got: [VideoFrameHeader] = []
        for key in [true, false, false] {
            sender.push(frame(key))
            let data = try await viewer.receiveSecure()
            let (h, _) = try XCTUnwrap(VideoFrameHeader.decode(data))
            got.append(h)
        }
        XCTAssertEqual(got.map(\.number), [1, 2, 3])
        XCTAssertEqual(got.map(\.keyframe), [true, false, false])
        XCTAssertEqual(got[0].pointWidth, 8)
        sender.stop(); source.cancel(); viewer.cancel()
    }

    func testASlowViewerCostsFramesNotDelay() async throws {
        let (source, viewer) = try await linkPair()
        let sender = FrameSender(link: source)
        let dropped = expectation(description: "dropped")
        dropped.assertForOverFulfill = false
        sender.onDropped = { dropped.fulfill() }
        // Nobody reads: the socket fills, and frames must be dropped instead of queueing up.
        // Spaced like real frames, so the drop comes from the full socket, not a burst.
        sender.push(frame(true, size: 400_000))
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 16_000_000)
            sender.push(frame(false, size: 400_000))
        }
        await fulfillment(of: [dropped], timeout: 5)
        sender.push(frame(false)); sender.push(frame(true))   // recovery starts at the next keyframe
        var numbers: [(UInt32, Bool)] = []
        while numbers.last?.1 != true || numbers.count < 2 {
            let data = try await viewer.receiveSecure()
            let (h, _) = try XCTUnwrap(VideoFrameHeader.decode(data))
            numbers.append((h.number, h.keyframe))
            XCTAssertLessThan(numbers.count, 6, "at most the frames already on their way, then the keyframe")
        }
        XCTAssertTrue(numbers.first!.1, "the first frame was the keyframe")
        XCTAssertTrue(numbers.last!.1, "after the drop, the next frame through is a keyframe")
        sender.stop(); source.cancel(); viewer.cancel()
    }
}

/// Remote windows sits behind its own switch, off by default, and does nothing while off.
@MainActor
final class RemoteWindowsSwitchTests: XCTestCase {
    private func settings() throws -> AppSettings {
        AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "kmctrl.tests.\(UUID())")))
    }

    private func linkPair() async throws -> (PeerLink, PeerLink) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let a = PeerLink(stream: POSIXByteStream(fd: fds[0])), b = PeerLink(stream: POSIXByteStream(fd: fds[1]))
        async let x: Void = a.handshake(localName: "Home", identity: Curve25519.Signing.PrivateKey())
        async let y: Void = b.handshake(localName: "Work", identity: Curve25519.Signing.PrivateKey())
        _ = try await (x, y)
        b.stream.setReadTimeout(5)
        return (a, b)
    }

    /// What a viewer hears back when it asks this Mac for windows.
    private func reply(from s: AppSettings) async throws -> WindowMessage {
        let (source, viewer) = try await linkPair()
        let service = WindowShareService(settings: s)
        async let done: Void = service.accept(source, trusted: true)
        let data = try await viewer.receiveSecure()
        await done
        viewer.cancel()
        XCTAssertEqual(data.first, WindowWire.json)
        return try JSONDecoder().decode(WindowMessage.self, from: data.dropFirst())
    }

    func testOffByDefault() throws {
        let s = try settings()
        XCTAssertFalse(s.remoteWindowsEnabled)
        XCTAssertFalse(s.shareWindows)
    }

    func testWindowRequestsAreRefusedWhileOff() async throws {
        let s = try settings()
        s.shareWindows = true            // sharing on, but the feature itself off
        let m = try await reply(from: s)
        XCTAssertEqual(m.kind, .windows)
        XCTAssertEqual(m.accepted, false)
        XCTAssertTrue(m.reason?.contains("Remote windows is turned off") == true, m.reason ?? "")
        XCTAssertNil(m.windows, "nothing about this Mac's windows is sent")
    }

    func testSharingNeedsItsOwnSwitchToo() async throws {
        let s = try settings()
        s.remoteWindowsEnabled = true
        let m = try await reply(from: s)
        XCTAssertEqual(m.accepted, false)
        XCTAssertTrue(m.reason?.contains("Sharing windows is turned off") == true, m.reason ?? "")
    }

    func testViewerStaysIdleWhileOff() throws {
        let viewer = WindowViewerService()
        let peer = try XCTUnwrap(Peer.manual(host: "127.0.0.1", port: 9))
        viewer.choose(from: peer, localName: "Work")
        XCTAssertNil(viewer.picking, "no picker, no connection")
    }
}
