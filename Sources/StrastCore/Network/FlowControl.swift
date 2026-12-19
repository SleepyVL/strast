import Foundation

//Decides for each receiver if a frame gets sent or dropped, so a slow one stays close to live
//TCP never loses data, it just delivers it later and later, and an old picture is no use on a mirror
//Each receiver gets its own ClientPacer so one slow one doesn't hold the others back
public struct ClientPacer: Sendable
{
    public enum Decision: Equatable, Sendable
    {
        case send
        case drop
    }

    public let maximumLagMicros: Int64 //How far behind before frames get dropped, in time so it works the same on any link
    public let maximumBytesInFlight: UInt64 //Backup limit in bytes in case acks stop coming altogether
    public private(set) var bytesSent: UInt64 = 0
    public private(set) var bytesAcknowledged: UInt64 = 0
    public private(set) var waitingForKeyframe = true //True until a keyframe goes out (at the start, when one is asked for, or after a drop)
    public private(set) var framesDropped: UInt64 = 0
    public private(set) var lastKeyframeStartOffset: UInt64? //Where the last keyframe starts in the byte count, used by receiverRequestedKeyframe

    //Messages not confirmed yet, oldest first: where each one ends in the byte count and when it was sent
    private var unacknowledged: [(end: UInt64, sentAtMicros: Int64)] = []

    public private(set) var deliveryRateBytesPerSecond: Double = 0 //How fast the receiver reads while it has data waiting, smoothed, 0 until measured
    public private(set) var deliveryRateIsLinkLimited = false //True when the last measurement showed the link was the bottleneck
    public private(set) var rateSampledAtMicros: Int64?
    private var rateWindowStartMicros: Int64?
    private var rateWindowStartBytes: UInt64 = 0
    private var rateWindowStartSentAtMicros: Int64 = 0 //When the last acked byte at the start of the window was sent

    //A rate older than a second is ignored, so an old slow spell can't cause drops after the link recovers
    public static let rateMaximumAgeMicros: Int64 = 1_000_000

    public init(maximumLagMicros: Int64 = 250_000, maximumBytesInFlight: UInt64 = 16 * 1024 * 1024)
    {
        self.maximumLagMicros = max(maximumLagMicros, 1)
        self.maximumBytesInFlight = max(maximumBytesInFlight, 1)
    }

    public var bytesInFlight: UInt64
    {
        bytesSent > bytesAcknowledged ? bytesSent - bytesAcknowledged : 0
    }

    //How long ago the oldest unconfirmed message was sent, 0 when everything is confirmed
    public func lagMicros(nowMicros: Int64) -> Int64
    {
        guard let oldest = unacknowledged.first else
        {
            return 0
        }
        return max(0, nowMicros - oldest.sentAtMicros)
    }

    //How long the data in flight will take to reach the receiver at its measured rate
    //nil when there's no rate to trust (none yet, over a second old, or the link was keeping up)
    public func drainTimeMicros(nowMicros: Int64) -> Int64?
    {
        guard deliveryRateBytesPerSecond > 0, deliveryRateIsLinkLimited, let sampledAt = rateSampledAtMicros, nowMicros - sampledAt <= Self.rateMaximumAgeMicros else
        {
            return nil
        }
        return Int64(Double(bytesInFlight) / deliveryRateBytesPerSecond * 1_000_000)
    }

    public func isBehind(nowMicros: Int64) -> Bool
    {
        let lag = lagMicros(nowMicros: nowMicros)
        if lag > maximumLagMicros || bytesInFlight > maximumBytesInFlight
        {
            return true
        }
        //Early warning, on a slow link the backlog can already take ages to clear before anything is 250 ms old
        //Only used once the oldest message has waited a quarter of the limit, so a normal Wi-Fi hiccup doesn't count
        if lag > maximumLagMicros / 4, let drain = drainTimeMicros(nowMicros: nowMicros), drain > maximumLagMicros
        {
            return true
        }
        return false
    }

    //True when waiting for a keyframe and there's room for one, so the sender should make one soon
    //Uses half the limits so a receiver that has only just caught up doesn't go straight back to behind
    public func wantsKeyframe(nowMicros: Int64) -> Bool
    {
        waitingForKeyframe && lagMicros(nowMicros: nowMicros) <= maximumLagMicros / 2 && bytesInFlight <= maximumBytesInFlight / 2
    }

    //Should this frame go to this receiver?
    public mutating func decide(isKeyframe: Bool, nowMicros: Int64) -> Decision
    {
        let behind = isBehind(nowMicros: nowMicros)
        if isKeyframe
        {
            if behind
            {
                //Still backed up, a big keyframe now would only add to it
                waitingForKeyframe = true
                framesDropped += 1
                return .drop
            }
            waitingForKeyframe = false
            lastKeyframeStartOffset = bytesSent //It gets sent straight after this, so it starts here
            return .send
        }

        if waitingForKeyframe
        {
            //Ordinary frames only hold the changes from the frame before, so they're useless until a keyframe (full picture) arrives
            framesDropped += 1
            return .drop
        }

        if behind
        {
            waitingForKeyframe = true
            framesDropped += 1
            return .drop
        }
        return .send
    }

    public mutating func recordSent(_ byteCount: Int, nowMicros: Int64)
    {
        bytesSent += UInt64(max(byteCount, 0))
        unacknowledged.append((bytesSent, nowMicros))
    }

    public mutating func recordAcknowledged(total: UInt64, nowMicros: Int64)
    {
        guard total > bytesAcknowledged else //Acks only go up, a lower one is ignored
        {
            return
        }
        bytesAcknowledged = min(total, bytesSent)
        //Finds when the last confirmed byte was sent, each message goes out in one go so all its bytes share that time
        let lastAckedSentAt = unacknowledged.first { $0.end >= bytesAcknowledged }?.sentAtMicros ?? nowMicros
        //Forget every message that has been read in full
        let confirmed = unacknowledged.prefix { $0.end <= bytesAcknowledged }.count
        unacknowledged.removeFirst(confirmed)
        updateDeliveryRate(nowMicros: nowMicros, lastAckedSentAtMicros: lastAckedSentAt)
    }

    //Measures how fast the receiver reads over at least 100 ms, only while it had data waiting
    //If it took clearly longer to confirm the bytes than we took to send them (over 1.25x) the link is the bottleneck and the rate is real
    //If not it's only our own bitrate, so it can only raise the estimate
    private mutating func updateDeliveryRate(nowMicros: Int64, lastAckedSentAtMicros: Int64)
    {
        if bytesInFlight == 0
        {
            //All caught up, so this window ends without a measurement
            rateWindowStartMicros = nil
            return
        }
        guard let start = rateWindowStartMicros else
        {
            startRateWindow(nowMicros: nowMicros, lastAckedSentAtMicros: lastAckedSentAtMicros)
            return
        }
        let elapsed = nowMicros - start
        guard elapsed >= 100_000 else
        {
            return
        }
        let rate = Double(bytesAcknowledged - rateWindowStartBytes) / (Double(elapsed) / 1_000_000)
        let sendingTook = lastAckedSentAtMicros - rateWindowStartSentAtMicros
        let linkLimited = Double(sendingTook) < Double(elapsed) * 0.8
        if linkLimited
        {
            if deliveryRateBytesPerSecond == 0 || !deliveryRateIsLinkLimited
            {
                //First real measurement of the link replaces the estimate, the old one was only a lower limit
                deliveryRateBytesPerSecond = rate
            }
            else
            {
                //Smooth it so one odd window doesn't swing the estimate too far
                deliveryRateBytesPerSecond = deliveryRateBytesPerSecond * 0.7 + rate * 0.3
            }
        }
        else
        {
            //The link carried everything we gave it, so it's at least this fast
            deliveryRateBytesPerSecond = max(deliveryRateBytesPerSecond, rate)
        }
        deliveryRateIsLinkLimited = linkLimited
        rateSampledAtMicros = nowMicros
        startRateWindow(nowMicros: nowMicros, lastAckedSentAtMicros: lastAckedSentAtMicros)
    }

    private mutating func startRateWindow(nowMicros: Int64, lastAckedSentAtMicros: Int64)
    {
        rateWindowStartMicros = nowMicros
        rateWindowStartBytes = bytesAcknowledged
        rateWindowStartSentAtMicros = lastAckedSentAtMicros
    }

    //Makes this receiver start again from a keyframe (its decoder broke or the stream changed size)
    public mutating func requireKeyframe()
    {
        waitingForKeyframe = true
    }

    //consumedBytes is how much the receiver had read when it asked for a keyframe
    //If it hadn't reached our last keyframe yet, that one is already on its way and answers it
    //Acting on it anyway would drop the frames after that keyframe and freeze the picture
    public mutating func receiverRequestedKeyframe(consumedBytes: UInt64?) -> Bool
    {
        if let consumedBytes, let start = lastKeyframeStartOffset, consumedBytes <= start
        {
            return false
        }
        requireKeyframe()
        return true
    }
}

//Stops forced keyframes happening too often
//Every receiver shares one encoder, so one receiver that keeps asking would flood everyone with big frames
public struct KeyframeRequestLimiter: Sendable
{
    public let minimumIntervalMicros: Int64
    private var lastForcedMicros: Int64?

    public init(minimumIntervalMicros: Int64)
    {
        self.minimumIntervalMicros = minimumIntervalMicros
    }

    //True if a keyframe could be forced now, only checks and doesn't change anything
    public func wouldAllow(nowMicros: Int64) -> Bool
    {
        guard let last = lastForcedMicros else
        {
            return true
        }
        return nowMicros - last >= minimumIntervalMicros
    }

    //Returns true and saves the time if a keyframe can be forced now
    public mutating func allow(nowMicros: Int64) -> Bool
    {
        if let last = lastForcedMicros, nowMicros - last < minimumIntervalMicros
        {
            return false
        }
        lastForcedMicros = nowMicros
        return true
    }
}
