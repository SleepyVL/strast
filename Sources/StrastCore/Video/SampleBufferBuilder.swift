import CoreMedia
import Foundation

public enum VideoError: Error, CustomStringConvertible
{
    case encoderUnavailable(OSStatus)
    case decoderUnavailable(OSStatus)
    case badConfig(String)
    case sampleBufferFailed(OSStatus)
    case decodeFailed(OSStatus)

    public var description: String
    {
        switch self
        {
        case .encoderUnavailable(let status):
            return "couldn't create an H.264 encoder (OSStatus \(status))"
        case .decoderUnavailable(let status):
            return "couldn't create an H.264 decoder (OSStatus \(status))"
        case .badConfig(let detail):
            return "bad stream config: \(detail)"
        case .sampleBufferFailed(let status):
            return "couldn't wrap a frame for decoding (OSStatus \(status))"
        case .decodeFailed(let status):
            return "decoding a frame failed (OSStatus \(status))"
        }
    }
}

//Apple's decoders don't take raw bytes, they want a CMSampleBuffer: the bytes plus a format
//description (codec, size, SPS and PPS) plus timing. This builds both from what came over the wire
public enum SampleBufferBuilder
{
    //Makes the format description from a config, made once per config and reused for each frame
    public static func formatDescription(for config: StreamConfig) throws -> CMVideoFormatDescription
    {
        guard config.codec == .h264 else
        {
            throw VideoError.badConfig("only H.264 is supported")
        }
        guard config.parameterSets.count >= 2, config.parameterSets.allSatisfy({ !$0.isEmpty }) else
        {
            throw VideoError.badConfig("H.264 needs an SPS and a PPS")
        }

        //The C function wants pointers to each parameter set, so copy them into memory we own
        //so the pointers stay valid for the whole call, then free it afterwards
        let buffers = config.parameterSets.map
        { set -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: set.count)
            _ = buffer.initialize(from: set)
            return buffer
        }
        defer
        {
            buffers.forEach { $0.deallocate() }
        }
        let pointers = buffers.map { UnsafePointer($0.baseAddress!) }
        let sizes = buffers.map { $0.count }

        var format: CMFormatDescription?
        let status = pointers.withUnsafeBufferPointer
        { pointerList in
            sizes.withUnsafeBufferPointer
            { sizeList in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointerList.baseAddress!,
                    parameterSetSizes: sizeList.baseAddress!,
                    nalUnitHeaderLength: Int32(config.nalLengthSize),
                    formatDescriptionOut: &format
                )
            }
        }
        guard status == noErr, let format else
        {
            throw VideoError.badConfig("CoreMedia rejected the SPS/PPS (OSStatus \(status))")
        }
        return format
    }

    //Wraps one frame's bytes in a CMSampleBuffer
    //displayImmediately shows it as soon as it's decoded instead of waiting for its timestamp, right for a live mirror
    public static func sampleBuffer(for frame: FrameMessage, format: CMVideoFormatDescription, displayImmediately: Bool = true) throws -> CMSampleBuffer
    {
        guard !frame.data.isEmpty else
        {
            throw VideoError.sampleBufferFailed(-1)
        }

        //A block buffer is CoreMedia's container for raw bytes
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: frame.data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: frame.data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block else
        {
            throw VideoError.sampleBufferFailed(status)
        }
        status = frame.data.withUnsafeBytes
        { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: frame.data.count)
        }
        guard status == kCMBlockBufferNoErr else
        {
            throw VideoError.sampleBufferFailed(status)
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: frame.presentationTimeMicros, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = frame.data.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else
        {
            throw VideoError.sampleBufferFailed(status)
        }

        //Attachments are per-sample flags, CoreMedia only gives them as CF types so they need casting
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true), CFArrayGetCount(attachments) > 0
        {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if displayImmediately
            {
                setFlag(dictionary, kCMSampleAttachmentKey_DisplayImmediately, true)
            }
            setFlag(dictionary, kCMSampleAttachmentKey_NotSync, !frame.isKeyframe) //Marks non-keyframes like the encoder did
        }
        return sampleBuffer
    }

    private static func setFlag(_ dictionary: CFMutableDictionary, _ key: CFString, _ value: Bool)
    {
        let boolean = value ? kCFBooleanTrue : kCFBooleanFalse
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(boolean!).toOpaque())
    }

    //CoreMedia marks every non-keyframe as NotSync, so no mark means a keyframe
    public static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool
    {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[String: Any]], let first = attachments.first else
        {
            return true
        }
        let notSync = first[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
        return !notSync
    }
}
