import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

//Wraps VTDecompressionSession, VideoToolbox's hardware decoder
//Only the headless receiver and tests use it, on screen AVSampleBufferDisplayLayer decodes by itself
public final class H264Decoder
{
    public typealias Output = (CVPixelBuffer, Int64) -> Void //Decoded picture and its timestamp, called on a VideoToolbox thread

    public let formatDescription: CMVideoFormatDescription
    private var session: VTDecompressionSession?
    private let output: Output
    private let failure: (OSStatus) -> Void

    public init(formatDescription: CMVideoFormatDescription, output: @escaping Output, failure: @escaping (OSStatus) -> Void = { _ in })
    {
        self.formatDescription = formatDescription
        self.output = output
        self.failure = failure
    }

    deinit
    {
        invalidate()
    }

    //Opens the decoder, separate from init so it can throw
    public func start() throws
    {
        //Same 4:2:0 layout the sender captures in, backed by IOSurface so the GPU can use it without copying
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else
        {
            throw VideoError.decoderUnavailable(status)
        }
        self.session = session
    }

    //True if this decoder can carry on with a new config (same codec and size)
    public func canAccept(_ format: CMVideoFormatDescription) -> Bool
    {
        guard let session else
        {
            return false
        }
        return VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format)
    }

    public func decode(_ sampleBuffer: CMSampleBuffer) throws
    {
        guard let session else
        {
            throw VideoError.decoderUnavailable(-1)
        }
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        )
        { [weak self] status, _, imageBuffer, presentationTime, _ in
            guard let self else
            {
                return
            }
            guard status == noErr, let imageBuffer else
            {
                self.failure(status)
                return
            }
            let micros = presentationTime.isValid ? Int64(CMTimeGetSeconds(presentationTime) * 1_000_000) : 0
            self.output(imageBuffer, micros)
        }
        if status != noErr
        {
            throw VideoError.decodeFailed(status)
        }
    }

    //Waits until every frame passed to decode() has come out
    public func finish()
    {
        guard let session else
        {
            return
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
    }

    public func invalidate()
    {
        guard let session else
        {
            return
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
        self.session = nil
    }
}
