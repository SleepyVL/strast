import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

//macOS only, the Mac is the only sender and some of these settings need a newer iOS
#if os(macOS)

//One compressed picture, ready to send
public struct EncodedFrame: Sendable
{
    public let isKeyframe: Bool
    public let presentationTimeMicros: Int64
    public let data: Data //AVCC NAL units, see FrameMessage
    public let parameterSets: [Data] //SPS and PPS, see StreamConfig
    public let nalLengthSize: Int
    public let width: Int
    public let height: Int

    public var config: StreamConfig
    {
        StreamConfig(codec: .h264, width: width, height: height, nalLengthSize: nalLengthSize, parameterSets: parameterSets)
    }
}

//Wraps VTCompressionSession, VideoToolbox's hardware encoder
//Compressed frames come back through output on a VideoToolbox thread a few ms later
public final class H264Encoder
{
    public struct Settings: Sendable
    {
        public var width: Int
        public var height: Int
        public var frameRate: Int
        public var bitrate: Int //Average bits per second
        //Seconds between keyframes. Shorter means a receiver recovers faster after a glitch,
        //longer gives better quality for the same bitrate because keyframes are big
        public var keyframeInterval: Double
        public var preferLowLatency: Bool //Use low-latency rate control (see makeSession)

        public init(width: Int, height: Int, frameRate: Int = 60, bitrate: Int = 30_000_000, keyframeInterval: Double = 2, preferLowLatency: Bool = true)
        {
            self.width = width
            self.height = height
            self.frameRate = frameRate
            self.bitrate = bitrate
            self.keyframeInterval = keyframeInterval
            self.preferLowLatency = preferLowLatency
        }
    }

    public let settings: Settings
    public private(set) var usesLowLatencyRateControl = false
    //nil when the encoder won't say, the low-latency one never does so encoderID is logged too
    public private(set) var usesHardware: Bool?
    //Which encoder got picked, "com.apple.videotoolbox.videoencoder.h264.rtvc" for low-latency
    //or "...ave.avc" for the normal hardware one
    public private(set) var encoderID = "unknown"
    public private(set) var refusedProperties: [String] = [] //Settings the encoder refused, not fatal, just logged

    //Called when the encoder breaks for good (after sleep or a media service restart) so the owner
    //can make a new one. Set it before the first encode, it can be called on any thread
    public var onFailure: ((OSStatus) -> Void)?

    private var session: VTCompressionSession?
    private let output: (EncodedFrame) -> Void
    private let lock = NSLock()
    private var pendingFrames = 0
    //Parameter sets only change with the picture size, so keep the last ones for the frames in between
    private var lastParameterSets: [Data] = []
    private var lastNalLengthSize = 4

    public init(settings: Settings, output: @escaping (EncodedFrame) -> Void) throws
    {
        self.settings = settings
        self.output = output

        if settings.preferLowLatency, let session = try? Self.makeSession(settings, lowLatency: true)
        {
            self.session = session
            usesLowLatencyRateControl = true
        }
        else
        {
            session = try Self.makeSession(settings, lowLatency: false)
        }
        configure()
    }

    deinit
    {
        invalidate()
    }

    //Frames still inside the encoder. If this climbs the caller should skip frames
    //instead of queueing them, queued frames are just extra latency
    public var framesInFlight: Int
    {
        lock.lock()
        defer
        {
            lock.unlock()
        }
        return pendingFrames
    }

    private static func makeSession(_ settings: Settings, lowLatency: Bool) throws -> VTCompressionSession
    {
        var specification: [String: Any] = [
            //Prefer the hardware encoder, Enable not Require so it still works (slowly) without one
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
        ]
        if lowLatency
        {
            //Low-latency rate control (macOS 11.3+) is made for video calls and screen sharing
            //It keeps every frame near the bit budget, normal mode allows big frames that show up as lag spikes
            specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String] = true
        }

        //Tells the encoder what pixel format to expect so it doesn't have to convert
        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: settings.width,
            kCVPixelBufferHeightKey as String: settings.height,
        ]

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(settings.width),
            height: Int32(settings.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: sourceAttributes as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else
        {
            throw VideoError.encoderUnavailable(status)
        }
        return session
    }

    private func configure()
    {
        guard let session else
        {
            return
        }

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue) //Encode each frame straight away, no looking ahead

        //No B-frames, they need later frames before they can come out so each one adds a frame of delay
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)

        //Profile is the set of H.264 features both ends use. High is the best one every Apple device decodes
        //in hardware, low-latency mode wants Constrained High (High with no B-frames)
        if usesLowLatencyRateControl
        {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
        }
        else
        {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        }

        set(kVTCompressionPropertyKey_AverageBitRate, settings.bitrate as CFNumber)

        //Hard cap of 1.5x the bitrate in any one second, as [bytes, seconds]
        let bytesPerSecondCap = Double(settings.bitrate) * 1.5 / 8
        set(kVTCompressionPropertyKey_DataRateLimits, [bytesPerSecondCap, 1.0] as CFArray)

        set(kVTCompressionPropertyKey_ExpectedFrameRate, settings.frameRate as CFNumber)

        //Keyframe limit as a frame count and a duration, the duration matters because
        //screen capture sends fewer frames when nothing moves
        let keyframeFrames = max(1, Int(Double(settings.frameRate) * settings.keyframeInterval))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, keyframeFrames as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, settings.keyframeInterval as CFNumber)

        //Speed over quality, a slightly softer picture is better than a late one
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)

        //Tags the colours so the receiver gets the right RGB back. Capture gives sRGB using the 709 matrix
        //sRGB and 709 share the same primaries so those say 709, but the brightness curve is sRGB's own
        //If the tags didn't match the pictures VideoToolbox would convert every frame and lose dark detail
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        VTCompressionSessionPrepareToEncodeFrames(session)

        //Checks if it really got the hardware encoder
        var hardware: CFBoolean?
        let status = withUnsafeMutablePointer(to: &hardware)
        { pointer in
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: kCFAllocatorDefault, valueOut: pointer)
        }
        if status == noErr, let hardware
        {
            usesHardware = CFBooleanGetValue(hardware)
        }

        var identifier: CFString?
        let identifierStatus = withUnsafeMutablePointer(to: &identifier)
        { pointer in
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_EncoderID, allocator: kCFAllocatorDefault, valueOut: pointer)
        }
        if identifierStatus == noErr, let identifier
        {
            encoderID = identifier as String
        }
    }

    private func set(_ key: CFString, _ value: CFTypeRef?)
    {
        guard let session else
        {
            return
        }
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr
        {
            refusedProperties.append(key as String)
        }
    }

    //Compresses one picture, forceKeyframe asks for a full picture straight away
    public func encode(_ pixelBuffer: CVPixelBuffer, presentationTimeMicros: Int64, forceKeyframe: Bool)
    {
        guard let session else
        {
            return
        }

        let time = CMTime(value: presentationTimeMicros, timescale: 1_000_000)
        var frameProperties: CFDictionary?
        if forceKeyframe
        {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
        }

        lock.lock()
        pendingFrames += 1
        lock.unlock()

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: time,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        )
        { [weak self] status, flags, sampleBuffer in
            self?.handleOutput(status: status, flags: flags, sampleBuffer: sampleBuffer)
        }

        if status != noErr
        {
            lock.lock()
            pendingFrames -= 1
            lock.unlock()
            Log.info("Encoder refused a frame (OSStatus \(status))")
            reportIfBroken(status)
        }
    }

    //These two mean the session is broken for good, not just one bad frame
    private func reportIfBroken(_ status: OSStatus)
    {
        if status == kVTInvalidSessionErr || status == kVTVideoEncoderMalfunctionErr
        {
            onFailure?(status)
        }
    }

    //Waits for every frame handed in to come out, used by tests and when shutting down
    public func flush()
    {
        guard let session else
        {
            return
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    public func invalidate()
    {
        guard let session else
        {
            return
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    private func handleOutput(status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?)
    {
        lock.lock()
        pendingFrames -= 1
        lock.unlock()

        guard status == noErr, !flags.contains(.frameDropped), let sampleBuffer else
        {
            reportIfBroken(status)
            return
        }

        let isKeyframe = SampleBufferBuilder.isKeyframe(sampleBuffer)
        if isKeyframe || lastParameterSets.isEmpty, let format = CMSampleBufferGetFormatDescription(sampleBuffer)
        {
            let (sets, nalLength) = Self.parameterSets(of: format)
            if !sets.isEmpty
            {
                lastParameterSets = sets
                lastNalLengthSize = nalLength
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else
        {
            return
        }
        //Copies the compressed bytes out of CoreMedia's buffer into our own Data
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copyStatus = data.withUnsafeMutableBytes
        { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard copyStatus == kCMBlockBufferNoErr else
        {
            return
        }

        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let micros = time.isValid ? Int64(CMTimeGetSeconds(time) * 1_000_000) : HostClock.nowMicros()

        output(EncodedFrame(
            isKeyframe: isKeyframe,
            presentationTimeMicros: micros,
            data: data,
            parameterSets: lastParameterSets,
            nalLengthSize: lastNalLengthSize,
            width: settings.width,
            height: settings.height
        ))
    }

    //Gets the SPS and PPS out of the format description VideoToolbox attaches
    static func parameterSets(of format: CMFormatDescription) -> ([Data], Int)
    {
        var count = 0
        var nalLength: Int32 = 4
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength)
        guard status == noErr else
        {
            return ([], 4)
        }

        var sets: [Data] = []
        for index in 0 ..< count
        {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let setStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            if setStatus == noErr, let pointer
            {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return (sets, Int(nalLength))
    }
}
#endif
