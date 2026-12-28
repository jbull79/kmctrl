import Foundation
import CoreMedia
import VideoToolbox

/// One encoded picture, ready to send.
struct EncodedFrame {
    var width: Int
    var height: Int
    var picture: Data            // H.264, AVCC (4-byte NAL lengths)
    var keyframe: Bool
    var parameterSets: [Data]    // SPS and PPS; keyframes only
    var capturedNs: UInt64       // host time the window changed on screen
}

/// Hardware H.264 tuned for delay, not size: VideoToolbox's low-latency rate control, real
/// time, no frame reordering, no frames held back, speed over quality, and a keyframe only when
/// asked for. Fed NV12 IOSurface frames straight from ScreenCaptureKit, so nothing is converted
/// or copied on the way in.
final class WindowEncoder: @unchecked Sendable {
    let width: Int32
    let height: Int32
    private let session: VTCompressionSession
    private let lock = NSLock()
    private var forceKeyframe = true
    var onFrame: ((EncodedFrame) -> Void)?

    enum EncoderError: Error { case unavailable(OSStatus) }

    init(width: Int, height: Int, fps: Int, bitrate: Int) throws {
        self.width = Int32(width); self.height = Int32(height)
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var made: VTCompressionSession?
        var status: OSStatus = -1
        // Low-latency rate control first; without it, still hardware only (software can't keep up).
        for lowLatency in [true, false] {
            var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
                                                imageBufferAttributes: attrs as CFDictionary, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &made)
            if status == noErr, made != nil {
                DebugLog.log("window: H.264 encoder \(width)×\(height), low-latency rate control \(lowLatency ? "on" : "off")")
                break
            }
        }
        guard status == noErr, let s = made else { throw EncoderError.unavailable(status) }
        session = s
        let profile: CFString
        if #available(macOS 12.0, *) { profile = kVTProfileLevel_H264_ConstrainedHigh_AutoLevel } else { profile = kVTProfileLevel_H264_High_AutoLevel }
        let props: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, profile),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 3600)),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 3600)),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate)),
            (kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0)),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v) }
        if #available(macOS 12.0, *) {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    /// The next frame will be a keyframe (a new viewer, or frames were dropped).
    func requestKeyframe() { lock.lock(); forceKeyframe = true; lock.unlock() }

    func setBitrate(_ bps: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
    }

    func encode(_ pixels: CVPixelBuffer, capturedNs: UInt64) {
        lock.lock(); let key = forceKeyframe; forceKeyframe = false; lock.unlock()
        let pts = CMTime(value: CMTimeValue(capturedNs / 1000), timescale: 1_000_000)
        let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample,
                  let frame = Self.frame(from: sample, width: Int(self.width), height: Int(self.height), capturedNs: capturedNs) else { return }
            self.onFrame?(frame)
        }
        if status != noErr {
            if key { requestKeyframe() }
            DebugLog.log("window: encode failed (\(status))", .warn)
        }
    }

    /// The picture and, on keyframes, the parameter sets the viewer needs to decode it.
    static func frame(from sample: CMSampleBuffer, width: Int, height: Int, capturedNs: UInt64) -> EncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return nil }
        var picture = Data(count: length)
        let copied = picture.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard copied == noErr else { return nil }
        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            keyframe = !notSync
        }
        var sets: [Data] = []
        if keyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?, size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &p,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let p {
                    sets.append(Data(bytes: p, count: size))
                }
            }
            if sets.isEmpty { return nil }
        }
        return EncodedFrame(width: width, height: height, picture: picture, keyframe: keyframe, parameterSets: sets, capturedNs: capturedNs)
    }
}
