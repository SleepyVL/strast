import AVFoundation
import CoreMedia
import Foundation

//Feeds frames into the display layer, which decodes the H.264 in hardware and shows it
//If the renderer fails (bad frame or iPad app in background) it needs a flush and a new keyframe
public final class DisplayLayerFeeder
{
    public let renderer: AVSampleBufferVideoRenderer //Part of the layer that takes the frames, safe on a background queue
    public var onNeedsKeyframe: (() -> Void)?
    public private(set) var framesEnqueued = 0
    private var waitingForKeyframe = true

    public init(layer: AVSampleBufferDisplayLayer)
    {
        renderer = layer.sampleBufferRenderer
    }

    //Returns true if the frame was handed to the layer
    @discardableResult
    public func enqueue(_ sampleBuffer: CMSampleBuffer, isKeyframe: Bool) -> Bool
    {
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding
        {
            if let error = renderer.error
            {
                Log.info("Display layer stopped (\(error.localizedDescription)), flushing and asking for a keyframe")
            }
            renderer.flush()
            waitingForKeyframe = true
            onNeedsKeyframe?()
        }

        if waitingForKeyframe
        {
            //Normal frames are only changes, so without a keyframe first the picture would be garbage
            guard isKeyframe else
            {
                return false
            }
            waitingForKeyframe = false
        }

        renderer.enqueue(sampleBuffer)
        framesEnqueued += 1
        return true
    }

    //Clears the queue when the stream changes size, the last picture stays on screen
    public func reset()
    {
        renderer.flush()
        waitingForKeyframe = true
    }

    //Also takes the picture off screen when the stream goes, so a frozen frame doesn't look like a hang
    public func clear()
    {
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        waitingForKeyframe = true
    }
}

//Joins a ReceiverClient to a DisplayLayerFeeder, the Mac and iPad apps give it their VideoView's layer
public final class ReceiverSession
{
    public let client: ReceiverClient
    public let feeder: DisplayLayerFeeder

    //Both called on the main queue so they can update the interface
    public var onStateChange: ((ReceiverClient.State) -> Void)?
    public var onPictureChange: ((Bool) -> Void)? //true once a picture is showing, false when it's lost

    private var showingPicture = false

    public init(target: ReceiverClient.Target, deviceName: String, displaySize: @escaping () -> (width: Int, height: Int), layer: AVSampleBufferDisplayLayer)
    {
        client = ReceiverClient(target: target, deviceName: deviceName, displaySize: displaySize)
        feeder = DisplayLayerFeeder(layer: layer)

        feeder.onNeedsKeyframe =
        { [weak client] in
            client?.requestKeyframe()
        }
        client.onFormat =
        { [weak self] _, _ in
            self?.feeder.reset()
        }
        client.onSample =
        { [weak self] sampleBuffer, frame in
            guard let self else
            {
                return
            }
            if self.feeder.enqueue(sampleBuffer, isKeyframe: frame.isKeyframe) && !self.showingPicture
            {
                self.showingPicture = true
                DispatchQueue.main.async
                {
                    self.onPictureChange?(true)
                }
            }
        }
        client.onStateChange =
        { [weak self] state in
            guard let self else
            {
                return
            }
            if !state.isStreaming && self.showingPicture
            {
                self.showingPicture = false
                self.feeder.clear() //Done on the client's queue so it can't clash with a frame arriving
                DispatchQueue.main.async
                {
                    self.onPictureChange?(false)
                }
            }
            DispatchQueue.main.async
            {
                self.onStateChange?(state)
            }
        }
    }

    public func start()
    {
        client.start()
    }

    public func stop()
    {
        client.stop()
    }
}

extension ReceiverClient.State
{
    public var isStreaming: Bool
    {
        if case .streaming = self
        {
            return true
        }
        return false
    }

    //Short line for the status overlay
    public var displayText: String
    {
        switch self
        {
        case .idle:
            return "Not connected"
        case .searching:
            return "Looking for a Strast sender on your network"
        case .connecting(let name):
            return "Connecting to \(name)"
        case .streaming(let name):
            return "Connected to \(name), waiting for the picture"
        case .retrying(let reason):
            return "\(reason)\nTrying again"
        }
    }
}
