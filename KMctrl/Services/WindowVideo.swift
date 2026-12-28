import Foundation
import CoreMedia

/// Turns received frames back into samples for `AVSampleBufferDisplayLayer`, which decodes them
/// in hardware and, with *display immediately* set, shows each as soon as it is decoded: no
/// jitter buffer, no presentation clock.
final class VideoSampleBuilder {
    private(set) var format: CMVideoFormatDescription?

    /// Nil until the first keyframe, or for a frame that can't be decoded; the caller then asks
    /// the source for a keyframe.
    func sample(header: VideoFrameHeader, picture: Data) -> CMSampleBuffer? {
        if header.keyframe {
            guard let f = Self.format(parameterSets: header.parameterSets) else { return nil }
            format = f
        }
        guard let format else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: picture.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: picture.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = picture.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: picture.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = picture.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !header.keyframe {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }

    static func format(parameterSets sets: [Data]) -> CMVideoFormatDescription? {
        guard sets.count >= 2 else { return nil }
        let copies = sets.map { [UInt8]($0) }
        var format: CMVideoFormatDescription?
        let status: OSStatus = withPointers(copies) { pointers in
            let sizes = copies.map(\.count)
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: copies.count,
                                                                       parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                       nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    /// Stable base addresses for every array at once (they must all stay valid for one call).
    private static func withPointers<R>(_ arrays: [[UInt8]], _ body: ([UnsafePointer<UInt8>]) -> R) -> R {
        func go(_ i: Int, _ acc: [UnsafePointer<UInt8>]) -> R {
            if i == arrays.count { return body(acc) }
            return arrays[i].withUnsafeBufferPointer { go(i + 1, acc + [$0.baseAddress!]) }
        }
        return go(0, [])
    }
}
