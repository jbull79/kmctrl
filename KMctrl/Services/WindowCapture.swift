import Foundation
import AppKit
import CoreMedia
import ScreenCaptureKit

/// Host time in nanoseconds: the clock ScreenCaptureKit stamps frames with, and DispatchTime's.
enum HostClock {
    static func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private static let timebase: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t
    }()

    static func ns(fromMach t: UInt64) -> UInt64 { t * UInt64(timebase.numer) / UInt64(max(timebase.denom, 1)) }
}

/// Captures one window with ScreenCaptureKit, as NV12 IOSurface frames that go straight to the
/// encoder. Only frames whose picture changed come out (an idle window costs nothing). After
/// the window stops changing, the last frame comes out again a few times, so the low-latency
/// encoder can sharpen what it blurred while things moved.
@available(macOS 12.3, *)
final class WindowCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "kmctrl.window.capture", qos: .userInteractive)
    private let window: SCWindow
    private let fps: Int
    private var stream: SCStream?
    private var config: SCStreamConfiguration

    /// Called on the capture queue with each frame and the host time it was on screen.
    var onFrame: ((CVPixelBuffer, UInt64) -> Void)?
    /// Called once when capture stops by itself (window closed, permission withdrawn).
    var onStop: ((String) -> Void)?

    // Capture-queue state for the repeats after motion stops.
    private var last: CVPixelBuffer?
    private var settleStep = 0
    private var settleTimer: DispatchSourceTimer?
    /// Gaps before each repeat, in ms after the previous one.
    static let settleGapsMs = [50, 70, 130]

    init(window: SCWindow, fps: Int, pixels: (width: Int, height: Int)) {
        self.window = window
        self.fps = fps
        config = Self.configuration(pixels: pixels, fps: fps)
    }

    static func configuration(pixels: (width: Int, height: Int), fps: Int) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = pixels.width
        c.height = pixels.height
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // A little under the frame period, so a frame that lands early isn't skipped.
        c.minimumFrameInterval = CMTime(value: 85, timescale: CMTimeScale(max(fps, 1) * 100))
        c.queueDepth = 5
        c.showsCursor = false               // the viewer shows its own pointer
        c.colorSpaceName = CGColorSpace.sRGB
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        return c
    }

    func start() async throws {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    /// The window changed size: capture at the new size from the next frame on.
    func resize(to pixels: (width: Int, height: Int)) async {
        let c = Self.configuration(pixels: pixels, fps: fps)
        config = c
        try? await stream?.updateConfiguration(c)
    }

    func stop() {
        queue.async { self.settleTimer?.cancel(); self.settleTimer = nil; self.last = nil }
        let s = stream; stream = nil
        Task { try? await s?.stopCapture() }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let infos = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = infos.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = sample.imageBuffer else { return }
        let shown = (info[.displayTime] as? UInt64).map(HostClock.ns(fromMach:)) ?? HostClock.nowNs()
        last = pixels
        settleStep = 0
        scheduleSettle()
        onFrame?(pixels, min(shown, HostClock.nowNs()))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.settleTimer?.cancel(); self.settleTimer = nil; self.last = nil }
        DebugLog.log("window: capture stopped — \(error.localizedDescription)", .warn)
        onStop?(error.localizedDescription)
    }

    private func scheduleSettle() {
        guard settleStep < Self.settleGapsMs.count else { return }
        let t: DispatchSourceTimer
        if let existing = settleTimer { t = existing } else {
            t = DispatchSource.makeTimerSource(queue: queue)
            t.setEventHandler { [weak self] in self?.settle() }
            t.resume()
            settleTimer = t
        }
        t.schedule(deadline: .now() + .milliseconds(Self.settleGapsMs[settleStep]), leeway: .milliseconds(5))
    }

    private func settle() {
        guard let last else { return }
        settleStep += 1
        onFrame?(last, HostClock.nowNs())
        if settleStep < Self.settleGapsMs.count { scheduleSettle() } else { settleTimer?.schedule(deadline: .distantFuture) }
    }
}
