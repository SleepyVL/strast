import CoreMedia
import CoreVideo
import Foundation
import StrastCore

//Receiver with no window for the tests, decodes with VideoToolbox and exits 0 once enough frames are done
final class HeadlessReceiver
{
    private let options: ReceiverOptions
    private let client: ReceiverClient
    private var decoder: H264Decoder?
    private var decoded = 0
    private var decodeErrors = 0
    private var firstDecodeMicros: Int64 = 0
    private var steadyStartMicros: Int64 = 0
    private var latencyTotalMicros: Int64 = 0
    private var latencyMaxMicros: Int64 = 0
    private var firstLatencyMicros: Int64 = 0
    private var finished = false

    init(options: ReceiverOptions)
    {
        self.options = options
        client = ReceiverClient(target: options.target, deviceName: options.deviceName, displaySize: { (0, 0) })
        client.readLimitBytesPerSecond = Int(options.throttleMbps * 1_000_000 / 8)
    }

    func start()
    {
        client.onFormat =
        { [weak self] _, format in
            self?.useFormat(format)
        }
        client.onSample =
        { [weak self] sampleBuffer, _ in
            self?.decode(sampleBuffer)
        }
        client.start()

        client.queue.asyncAfter(deadline: .now() + options.timeoutSeconds)
        { [weak self] in
            guard let self, !self.finished else
            {
                return
            }
            Log.info("Timed out after \(self.options.timeoutSeconds) s with \(self.decoded) of \(self.options.frameTarget) frames decoded")
            exit(1)
        }
    }

    private func useFormat(_ format: CMVideoFormatDescription)
    {
        if let decoder, decoder.canAccept(format)
        {
            return
        }
        decoder?.invalidate()
        let queue = client.queue
        let newDecoder = H264Decoder(formatDescription: format, output:
        { [weak self] _, presentationTimeMicros in
            //Comes in on a VideoToolbox thread, so hop back to the client's queue to touch the counters
            let now = HostClock.nowMicros()
            queue.async
            {
                self?.frameDecoded(presentationTimeMicros: presentationTimeMicros, at: now)
            }
        }, failure:
        { [weak self] status in
            queue.async
            {
                self?.decodeErrors += 1
                Log.info("Decode error (OSStatus \(status)), asking for a keyframe")
                self?.client.requestKeyframe()
            }
        })
        do
        {
            try newDecoder.start()
            decoder = newDecoder
        }
        catch
        {
            Log.info("Couldn't start the decoder: \(error)")
            exit(1)
        }
    }

    private func decode(_ sampleBuffer: CMSampleBuffer)
    {
        do
        {
            try decoder?.decode(sampleBuffer)
        }
        catch
        {
            decodeErrors += 1
            Log.info("\(error)")
            client.requestKeyframe()
        }
    }

    private func frameDecoded(presentationTimeMicros: Int64, at now: Int64)
    {
        guard !finished else
        {
            return
        }
        decoded += 1
        if decoded == 1
        {
            firstDecodeMicros = now
            Log.info("First frame decoded")
        }
        if decoded == 11 //Steady frame rate starts here as the first few frames come in a burst while the encoder warms up
        {
            steadyStartMicros = now
        }

        //Capture to decode time, only right when both ends are on the same Mac as they share a clock
        //First frame waits for the encoder to start so it's kept out of the average
        let latency = now - presentationTimeMicros
        if decoded == 1
        {
            firstLatencyMicros = latency
        }
        else
        {
            latencyTotalMicros += latency
            latencyMaxMicros = max(latencyMaxMicros, latency)
        }

        if decoded >= options.frameTarget
        {
            finished = true
            let seconds = Double(now - firstDecodeMicros) / 1_000_000
            let fps = seconds > 0 ? Double(decoded - 1) / seconds : 0
            let meanLatency = Double(latencyTotalMicros) / Double(max(1, decoded - 1)) / 1000
            let maxLatency = Double(latencyMaxMicros) / 1000
            let firstLatency = Double(firstLatencyMicros) / 1000
            var steady = ""
            if decoded > 20
            {
                let steadySeconds = Double(now - steadyStartMicros) / 1_000_000
                steady = String(format: ", steady %.1f fps after the first 10", Double(decoded - 11) / steadySeconds)
            }
            Log.info(String(format: "Decoded %d frames in %.2f s (%.1f fps overall%@), %d decode errors", decoded, seconds, fps, steady, decodeErrors))
            Log.info(String(format: "Capture to decode latency, same-machine clock: first frame %.1f ms, then mean %.1f ms, max %.1f ms", firstLatency, meanLatency, maxLatency))
            decoder?.invalidate()
            exit(decodeErrors == 0 ? 0 : 1)
        }
    }
}
