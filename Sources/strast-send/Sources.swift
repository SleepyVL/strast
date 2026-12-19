import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import StrastCore

//Where the pictures come from

//Sends moving test frames on a timer, needs no permissions so it can be tested automatically
final class TestPatternFeeder
{
    private let pipeline: SenderPipeline
    private let pattern: TestPatternSource
    private let frameRate: Int
    private var timer: DispatchSourceTimer?
    private var index = 0

    init(pipeline: SenderPipeline, width: Int, height: Int, frameRate: Int)
    {
        self.pipeline = pipeline
        self.pattern = TestPatternSource(width: width, height: height)
        self.frameRate = frameRate
    }

    var size: (width: Int, height: Int)
    {
        (pattern.width, pattern.height)
    }

    func start()
    {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: pipeline.queue)
        let interval = 1.0 / Double(frameRate)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler
        { [weak self] in
            self?.tick()
        }
        timer.resume()
        self.timer = timer
    }

    func stop()
    {
        timer?.cancel()
        timer = nil
    }

    private func tick()
    {
        index += 1
        //Only draws when someone is watching, plus one a second so there's always a recent picture
        guard pipeline.hasReceivers || index % frameRate == 1 else
        {
            return
        }
        if let buffer = pattern.makeFrame(index: index)
        {
            pipeline.submit(buffer, presentationTimeMicros: HostClock.nowMicros())
        }
    }
}

enum CaptureError: Error, CustomStringConvertible
{
    case noPermission
    case noDisplays
    case noSuchDisplay(Int, Int)

    var description: String
    {
        switch self
        {
        case .noPermission:
            return "Screen Recording permission hasn't been granted"
        case .noDisplays:
            return "ScreenCaptureKit found no displays"
        case .noSuchDisplay(let wanted, let count):
            return "there's no display \(wanted), this Mac has \(count) (see --list-displays)"
        }
    }
}

//Captures a real display with ScreenCaptureKit
final class ScreenCaptureFeeder: NSObject, SCStreamOutput, SCStreamDelegate
{
    private let pipeline: SenderPipeline
    private let displayNumber: Int?
    private let frameRate: Int
    private let showCursor: Bool
    private var stream: SCStream?
    private(set) var captureSize = (width: 0, height: 0)
    private var displayID: CGDirectDisplayID = 0 //Saved so a resolution change can be followed
    private var watchingForChanges = false

    init(pipeline: SenderPipeline, displayNumber: Int?, frameRate: Int, showCursor: Bool)
    {
        self.pipeline = pipeline
        self.displayNumber = displayNumber
        self.frameRate = frameRate
        self.showCursor = showCursor
    }

    //Prints the displays ScreenCaptureKit can see
    static func listDisplays() async throws
    {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        for (index, display) in content.displays.enumerated()
        {
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let size = pixelSize(of: filter)
            let main = display.displayID == mainID ? ", main display" : ""
            print("  \(index + 1): display ID \(display.displayID), \(display.width)x\(display.height) points, \(size.width)x\(size.height) pixels\(main)")
        }
    }

    //Size in pixels (points times 2 on Retina), capturing at this size gives a sharp 1:1 picture
    static func pixelSize(of filter: SCContentFilter) -> (width: Int, height: Int)
    {
        let scale = CGFloat(filter.pointPixelScale)
        let width = Int((filter.contentRect.width * scale).rounded())
        let height = Int((filter.contentRect.height * scale).rounded())
        return (width & ~1, height & ~1) //4:2:0 colour needs even numbers
    }

    func start() async throws
    {
        //Asking for the shareable content triggers the Screen Recording permission check
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else
        {
            throw CaptureError.noDisplays
        }

        let display: SCDisplay
        if let displayNumber
        {
            guard displayNumber <= content.displays.count else
            {
                throw CaptureError.noSuchDisplay(displayNumber, content.displays.count)
            }
            display = content.displays[displayNumber - 1]
        }
        else
        {
            let mainID = CGMainDisplayID()
            display = content.displays.first { $0.displayID == mainID } ?? content.displays[0]
        }

        //Whole display, nothing left out
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let size = Self.pixelSize(of: filter)
        captureSize = size
        displayID = display.displayID

        let stream = SCStream(filter: filter, configuration: makeConfiguration(size), delegate: self)
        //Frames go straight onto the pipeline's queue
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: pipeline.queue)
        try await stream.startCapture()
        self.stream = stream
        Log.info("Capturing display \(display.displayID) at \(size.width)x\(size.height) pixels")

        //ScreenCaptureKit keeps the old size if the resolution changes, so the picture goes blurry
        //This gets macOS to tell us when the display changes so we can follow it
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        if CGDisplayRegisterReconfigurationCallback(Self.displayReconfigured, userInfo) == .success
        {
            watchingForChanges = true
        }
    }

    //Sets up the capture settings for a given pixel size
    private func makeConfiguration(_ size: (width: Int, height: Int)) -> SCStreamConfiguration
    {
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange //"420v", the hardware encoder takes this directly so no colour conversion
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate)) //Caps it at frameRate fps
        configuration.showsCursor = showCursor
        configuration.queueDepth = 6 //A few spare frames stops capture stalling while the encoder holds onto one
        configuration.capturesAudio = false
        return configuration
    }

    func stop()
    {
        if watchingForChanges
        {
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
            watchingForChanges = false
        }
        stream?.stopCapture(completionHandler: nil)
        stream = nil
    }

    //macOS calls this on the main thread when a display changes
    //It's a plain C function so the feeder gets passed back in through userInfo
    private static let displayReconfigured: CGDisplayReconfigurationCallBack =
    { display, flags, userInfo in
        //Every change is announced before and after, only the after one has the new resolution
        guard let userInfo, !flags.contains(.beginConfigurationFlag), flags.contains(.setModeFlag) || flags.contains(.desktopShapeChangedFlag) else
        {
            return
        }
        let feeder = Unmanaged<ScreenCaptureFeeder>.fromOpaque(userInfo).takeUnretainedValue()
        guard display == feeder.displayID else
        {
            return
        }
        Task
        {
            await feeder.followDisplayChange()
        }
    }

    //Fetches the display again and points the capture at its new size
    //The pipeline then makes a new encoder and receivers get a new config and keyframe
    private func followDisplayChange() async
    {
        try? await Task.sleep(nanoseconds: 300_000_000) //Gives the window server a moment to finish the change
        guard let stream else
        {
            return
        }
        do
        {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else
            {
                Log.info("Display \(displayID) changed and can't be found any more")
                return
            }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let size = Self.pixelSize(of: filter)
            guard size != captureSize else
            {
                return
            }
            try await stream.updateContentFilter(filter)
            try await stream.updateConfiguration(makeConfiguration(size))
            captureSize = size
            //Updates the size receivers are told in the hello
            pipeline.updateDisplaySize(width: size.width, height: size.height)
            Log.info("The display's resolution changed, now capturing at \(size.width)x\(size.height) pixels")
        }
        catch
        {
            Log.info("Couldn't follow the display's resolution change: \(error.localizedDescription)")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType)
    {
        guard type == .screen, sampleBuffer.isValid else
        {
            return
        }

        //Only "complete" frames are a new picture, skips idle, blank or half finished ones
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        guard let statusValue = attachments?.first?[.status] as? Int, SCFrameStatus(rawValue: statusValue) == .complete else
        {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else
        {
            return
        }

        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let micros = time.isValid ? Int64(CMTimeGetSeconds(time) * 1_000_000) : HostClock.nowMicros()
        pipeline.submit(pixelBuffer, presentationTimeMicros: micros)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error)
    {
        Log.info("Screen capture stopped: \(error.localizedDescription)")
        exit(1)
    }
}
