import CoreVideo
import Foundation
import StrastCore

//Takes pictures from the source, encodes them and sends them out through the server
//Everything runs on one serial queue so no locks are needed
final class SenderPipeline
{
    struct Settings
    {
        var frameRate: Int
        var bitrate: Int
        var keyframeInterval: Double
        var preferLowLatency: Bool
    }

    let queue: DispatchQueue
    let server: StreamServer
    private let settings: Settings
    private var encoder: H264Encoder?

    //Set when a receiver needs a keyframe, only cleared once one comes out of the encoder in case it drops the frame
    private var keyframeRequested = false
    //Max one forced keyframe a second, keyframes are big so one bad receiver can't drag everyone's quality down
    private var limiter = KeyframeRequestLimiter(minimumIntervalMicros: 1_000_000)

    //ScreenCaptureKit only sends frames when the screen changes, so keep the last one to re-encode for new receivers
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastSubmitMicros: Int64 = 0
    private var lastEncodedTimeMicros: Int64 = 0
    private var idleTimer: DispatchSourceTimer?

    //Stats
    private var framesEncoded = 0
    private var keyframesEncoded = 0
    private var keyframeBytes = 0
    private var framesSkippedBusyEncoder = 0
    private var statsTimer: DispatchSourceTimer?
    private let statsInterval = 5.0

    init(settings: Settings, server: StreamServer, queue: DispatchQueue)
    {
        self.settings = settings
        self.server = server
        self.queue = queue
        server.onKeyframeNeeded =
        { [weak self] in
            self?.keyframeRequested = true
        }
    }

    func start()
    {
        let idle = DispatchSource.makeTimerSource(queue: queue)
        idle.schedule(deadline: .now() + 0.1, repeating: 0.1)
        idle.setEventHandler
        { [weak self] in
            self?.checkIdleKeyframe()
        }
        idle.resume()
        idleTimer = idle

        let stats = DispatchSource.makeTimerSource(queue: queue)
        stats.schedule(deadline: .now() + statsInterval, repeating: statsInterval)
        stats.setEventHandler
        { [weak self] in
            self?.printStats()
        }
        stats.resume()
        statsTimer = stats
    }

    func stop()
    {
        idleTimer?.cancel()
        statsTimer?.cancel()
        encoder?.invalidate()
        encoder = nil
    }

    //Gives the server the new picture size for its hello, safe to call from any thread
    func updateDisplaySize(width: Int, height: Int)
    {
        queue.async
        {
            self.server.setDisplaySize(width: width, height: height)
        }
    }

    var hasReceivers: Bool
    {
        server.readyClientCount > 0
    }

    //New picture from the source, must be called on queue
    func submit(_ pixelBuffer: CVPixelBuffer, presentationTimeMicros: Int64)
    {
        lastPixelBuffer = pixelBuffer
        lastSubmitMicros = HostClock.nowMicros()

        //Starts the encoder early so the first receiver gets a picture straight away
        _ = encoderFor(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))

        guard hasReceivers else //Nobody watching so don't bother encoding, saves power
        {
            return
        }
        encode(pixelBuffer, presentationTimeMicros: presentationTimeMicros)
    }

    private func encode(_ pixelBuffer: CVPixelBuffer, presentationTimeMicros: Int64)
    {
        guard let encoder = encoderFor(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)) else
        {
            return
        }

        if encoder.framesInFlight >= 3 //Encoder isn't keeping up, so skip this frame instead of adding delay
        {
            framesSkippedBusyEncoder += 1
            return
        }

        //Only retries a lost keyframe once a second
        let now = HostClock.nowMicros()
        let force = keyframeRequested && limiter.allow(nowMicros: now)

        let time = max(presentationTimeMicros, lastEncodedTimeMicros + 1) //Timestamps must always go up, even for an old picture
        lastEncodedTimeMicros = time
        encoder.encode(pixelBuffer, presentationTimeMicros: time, forceKeyframe: force)
    }

    //Makes a new encoder on the first frame or when the picture size changes
    private func encoderFor(width: Int, height: Int) -> H264Encoder?
    {
        if let encoder, encoder.settings.width == width, encoder.settings.height == height
        {
            return encoder
        }
        encoder?.invalidate()
        encoder = nil

        let encoderSettings = H264Encoder.Settings(
            width: width,
            height: height,
            frameRate: settings.frameRate,
            bitrate: settings.bitrate,
            keyframeInterval: settings.keyframeInterval,
            preferLowLatency: settings.preferLowLatency
        )
        do
        {
            let newEncoder = try H264Encoder(settings: encoderSettings)
            { [weak self] frame in
                //Called on a VideoToolbox thread, so hop back onto our queue
                self?.queue.async
                {
                    self?.handleEncoded(frame)
                }
            }
            let rateControl = newEncoder.usesLowLatencyRateControl ? "low-latency rate control" : "normal rate control"
            var hardware = ""
            if let usesHardware = newEncoder.usesHardware
            {
                hardware = usesHardware ? ", hardware" : ", software"
            }
            Log.info("Encoding \(width)x\(height) H.264 at up to \(settings.frameRate) fps, \(Format.megabits(perSecond: Double(settings.bitrate) / 8)), \(rateControl), encoder \(newEncoder.encoderID)\(hardware)")
            if !newEncoder.refusedProperties.isEmpty
            {
                Log.info("The encoder ignored these settings: \(newEncoder.refusedProperties.joined(separator: ", "))")
            }
            //If the encoder breaks, bin it so the next frame makes a new one
            //The === check stops a late failure from an old encoder killing the new one
            newEncoder.onFailure =
            { [weak self, weak newEncoder] status in
                self?.queue.async
                {
                    guard let self, let failed = newEncoder, self.encoder === failed else
                    {
                        return
                    }
                    Log.info("The encoder stopped working (OSStatus \(status)), starting a new one")
                    failed.invalidate()
                    self.encoder = nil
                    self.keyframeRequested = true //Receivers need a keyframe after the lost frames
                }
            }
            encoder = newEncoder
            //keyframeRequested is left alone, handleEncoded clears it once the keyframe comes out
            return newEncoder
        }
        catch
        {
            Log.info("Couldn't start the encoder: \(error)")
            return nil
        }
    }

    private func handleEncoded(_ frame: EncodedFrame)
    {
        framesEncoded += 1
        if frame.isKeyframe
        {
            keyframesEncoded += 1
            keyframeBytes += frame.data.count
            keyframeRequested = false //Whoever asked will get this one
        }
        server.broadcast(frame)
    }

    //Runs 10 times a second, re-encodes the last picture if a keyframe is wanted and the screen is still
    private func checkIdleKeyframe()
    {
        guard keyframeRequested, hasReceivers, let lastPixelBuffer else
        {
            return
        }
        let now = HostClock.nowMicros()
        //Waits until a real keyframe is allowed, a normal frame of a still screen is no use to them
        guard limiter.wouldAllow(nowMicros: now) else
        {
            return
        }
        if now - lastSubmitMicros > 150_000 //No new frames for 150ms
        {
            encode(lastPixelBuffer, presentationTimeMicros: now)
        }
    }

    private func printStats()
    {
        let lines = server.statsLines(interval: statsInterval)
        guard !lines.isEmpty else
        {
            resetStats()
            return
        }
        var summary = String(format: "Encoded %.1f fps (%d keyframes", Double(framesEncoded) / statsInterval, keyframesEncoded)
        if keyframesEncoded > 0
        {
            summary += ", about \(keyframeBytes / keyframesEncoded / 1024) KB each"
        }
        summary += ")"
        if framesSkippedBusyEncoder > 0
        {
            summary += ", skipped \(framesSkippedBusyEncoder) while the encoder was busy"
        }
        Log.info(summary + "\n" + lines.joined(separator: "\n"))
        resetStats()
    }

    private func resetStats()
    {
        framesEncoded = 0
        keyframesEncoded = 0
        keyframeBytes = 0
        framesSkippedBusyEncoder = 0
    }
}
