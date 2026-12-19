import Testing
@testable import StrastCore

//Tests for the backpressure rules with no network, times are made up microseconds

@Test func newClientWaitsForKeyframe()
{
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    #expect(pacer.wantsKeyframe(nowMicros: 0))
    let ordinary = pacer.decide(isKeyframe: false, nowMicros: 0)
    #expect(ordinary == .drop)
    let keyframe = pacer.decide(isKeyframe: true, nowMicros: 0)
    #expect(keyframe == .send)
    #expect(!pacer.waitingForKeyframe)
    let next = pacer.decide(isKeyframe: false, nowMicros: 16_000)
    #expect(next == .send)
}

@Test func fallingBehindDropsUntilCaughtUpAndKeyframe()
{
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    let first = pacer.decide(isKeyframe: true, nowMicros: 0)
    #expect(first == .send)
    pacer.recordSent(500, nowMicros: 0)
    pacer.recordSent(100, nowMicros: 16_000)

    //Nothing acked after 200 ms, behind but not past the limit yet
    let early = pacer.decide(isKeyframe: false, nowMicros: 200_000)
    #expect(early == .send)
    pacer.recordSent(100, nowMicros: 200_000)

    //300 ms since the oldest unconfirmed message so it's too far behind
    #expect(pacer.lagMicros(nowMicros: 300_000) == 300_000)
    let late = pacer.decide(isKeyframe: false, nowMicros: 300_000)
    #expect(late == .drop)
    #expect(pacer.waitingForKeyframe)

    //A keyframe while still behind gets held back too
    let heldKeyframe = pacer.decide(isKeyframe: true, nowMicros: 310_000)
    #expect(heldKeyframe == .drop)
    #expect(!pacer.wantsKeyframe(nowMicros: 310_000))

    //Receiver reads the first message, the oldest one left was sent at 16 ms so at 320 ms it's still 304 ms behind
    pacer.recordAcknowledged(total: 500, nowMicros: 320_000)
    #expect(pacer.lagMicros(nowMicros: 320_000) == 304_000)
    let stillWaiting = pacer.decide(isKeyframe: false, nowMicros: 320_000)
    #expect(stillWaiting == .drop)

    //It reads everything so it's caught up, wants a keyframe and gets one
    pacer.recordAcknowledged(total: 700, nowMicros: 330_000)
    #expect(pacer.lagMicros(nowMicros: 330_000) == 0)
    #expect(pacer.wantsKeyframe(nowMicros: 330_000))
    let fresh = pacer.decide(isKeyframe: true, nowMicros: 330_000)
    #expect(fresh == .send)
    let after = pacer.decide(isKeyframe: false, nowMicros: 346_000)
    #expect(after == .send)
    #expect(pacer.framesDropped == 3)
}

@Test func slowDeliveryRateTriggersEarlyWarning() throws
{
    //Sending 10 KB every 16 ms (5 Mbit/s) to a receiver that only reads 2.5 KB every 16 ms
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    var now: Int64 = 0
    let first = pacer.decide(isKeyframe: true, nowMicros: now)
    #expect(first == .send)
    var acknowledged: UInt64 = 0
    var firstBehindAt: Int64?
    for _ in 0 ..< 40
    {
        pacer.recordSent(10_000, nowMicros: now)
        now += 16_000
        acknowledged += 2_500
        pacer.recordAcknowledged(total: acknowledged, nowMicros: now)
        if firstBehindAt == nil && pacer.isBehind(nowMicros: now)
        {
            firstBehindAt = now
        }
    }
    //Has to notice well before the oldest message is 250 ms old
    let noticed = try #require(firstBehindAt)
    #expect(noticed < 250_000, "noticed at \(noticed)")
    #expect(pacer.deliveryRateBytesPerSecond > 100_000 && pacer.deliveryRateBytesPerSecond < 200_000)
}

@Test func fastLinkWithOldSlowRateIsNotBehind()
{
    //A rate measured in an earlier slow spell mustn't cause drops once the receiver keeps up
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    var now: Int64 = 0
    _ = pacer.decide(isKeyframe: true, nowMicros: now)
    //Slow spell, 50 KB waiting and 5 KB read every 50 ms
    pacer.recordSent(50_000, nowMicros: now)
    var acknowledged: UInt64 = 0
    for _ in 0 ..< 6
    {
        now += 50_000
        acknowledged += 5_000
        pacer.recordAcknowledged(total: acknowledged, nowMicros: now)
    }
    pacer.recordAcknowledged(total: 50_000, nowMicros: now)
    #expect(pacer.deliveryRateBytesPerSecond > 0)
    //Now a big frame goes out and gets read 5 ms later
    pacer.recordSent(200_000, nowMicros: now)
    #expect(!pacer.isBehind(nowMicros: now + 5_000))
}

//Pretend network link, one message at a time in order with a fixed speed and delay (extraDelay fakes a Wi-Fi hiccup)
//The receiver acks each message once all of it has arrived, like the real one
private struct SimulatedLink
{
    let bytesPerSecond: Double
    let oneWayMicros: Int64
    var extraDelay: (Int64) -> Int64 = { _ in 0 }
    private var freeAtMicros: Int64 = 0
    private var lastArrivalMicros: Int64 = 0
    private var acks: [(atMicros: Int64, total: UInt64)] = []

    init(megabitsPerSecond: Double, roundTripMicros: Int64, extraDelay: @escaping (Int64) -> Int64 = { _ in 0 })
    {
        bytesPerSecond = megabitsPerSecond * 125_000
        oneWayMicros = roundTripMicros / 2
        self.extraDelay = extraDelay
    }

    //Puts a message on the link now, totalSent is the pacer's byte count including it
    mutating func carry(_ size: Int, sentAtMicros: Int64, totalSent: UInt64)
    {
        let startMicros = max(sentAtMicros, freeAtMicros)
        freeAtMicros = startMicros + Int64(Double(size) / bytesPerSecond * 1_000_000)
        //TCP never reorders so a message can't overtake the one before it
        let arrival = max(freeAtMicros + oneWayMicros + extraDelay(freeAtMicros), lastArrivalMicros)
        lastArrivalMicros = arrival
        acks.append((arrival + oneWayMicros, totalSent))
    }

    //Gives the pacer every ack that has got back by now
    mutating func deliverAcks(upTo nowMicros: Int64, to pacer: inout ClientPacer)
    {
        while let first = acks.first, first.atMicros <= nowMicros
        {
            acks.removeFirst()
            pacer.recordAcknowledged(total: first.total, nowMicros: first.atMicros)
        }
    }
}

private struct StreamResult
{
    var framesSent = 0
    var framesDropped = 0
    var firstBehind: (atMicros: Int64, lagMicros: Int64)? //First frame time the pacer said behind, and the lag then
}

//Streams 60 fps over the link, frameSize gives each frame's size and if it's a keyframe (the first one always is)
private func stream(frames: Int, over link: inout SimulatedLink, pacer: inout ClientPacer, frameSize: (Int) -> (bytes: Int, isKeyframe: Bool)) -> StreamResult
{
    var result = StreamResult()
    for index in 0 ..< frames
    {
        let now = Int64(index) * 16_667
        link.deliverAcks(upTo: now, to: &pacer)
        if result.firstBehind == nil && pacer.isBehind(nowMicros: now)
        {
            result.firstBehind = (now, pacer.lagMicros(nowMicros: now))
        }
        let frame = index == 0 ? (bytes: frameSize(0).bytes, isKeyframe: true) : frameSize(index)
        if pacer.decide(isKeyframe: frame.isKeyframe, nowMicros: now) == .send
        {
            pacer.recordSent(frame.bytes, nowMicros: now)
            link.carry(frame.bytes, sentAtMicros: now, totalSent: pacer.bytesSent)
            result.framesSent += 1
        }
        else
        {
            result.framesDropped += 1
        }
    }
    return result
}

@Test func bigKeyframeOnHealthySlowRoundTripLinkIsNotBehind()
{
    //30 Mbit/s of video (62.5 KB frames at 60 fps) over a 90 Mbit/s link with a 25 ms round trip
    //The round trip is longer than the frame gap so the rate is only our bitrate, and the 800 KB keyframe takes over 62 ms to confirm
    //None of that means the link is struggling so nothing should get dropped
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    var link = SimulatedLink(megabitsPerSecond: 90, roundTripMicros: 25_000)
    let result = stream(frames: 300, over: &link, pacer: &pacer)
    { index in
        index == 120 ? (800_000, true) : (62_500, false)
    }
    #expect(result.framesDropped == 0)
    #expect(result.firstBehind == nil)
}

@Test func staleSlowRateThenLatencySpikeIsNotBehind()
{
    //An earlier slow spell measures 500 KB/s
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    var now: Int64 = -2_000_000
    _ = pacer.decide(isKeyframe: true, nowMicros: now)
    pacer.recordSent(200_000, nowMicros: now)
    var acknowledged: UInt64 = 0
    for _ in 0 ..< 8
    {
        now += 50_000
        acknowledged += 25_000
        pacer.recordAcknowledged(total: acknowledged, nowMicros: now)
    }
    #expect(pacer.deliveryRateBytesPerSecond > 400_000 && pacer.deliveryRateBytesPerSecond < 600_000)
    #expect(pacer.deliveryRateIsLinkLimited)

    //Then the link recovers (100 Mbit/s, 4 ms round trip) so every frame is confirmed before the next and no new rate gets measured
    //At 1.5 s the Wi-Fi stalls for 70 ms, the 250 ms limit allows that and so must the early warning
    var link = SimulatedLink(megabitsPerSecond: 100, roundTripMicros: 4_000)
    { doneMicros in
        doneMicros > 1_500_000 && doneMicros < 1_530_000 ? 70_000 : 0
    }
    let result = stream(frames: 180, over: &link, pacer: &pacer)
    { _ in
        (62_500, false)
    }
    #expect(result.framesDropped == 0)
    #expect(result.firstBehind == nil)
}

@Test func sustainedSlowLinkStillTripsEarlyWarning() throws
{
    //30 Mbit/s of video into an 8 Mbit/s link, the early warning has to notice before the oldest message is 250 ms old
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    var link = SimulatedLink(megabitsPerSecond: 8, roundTripMicros: 4_000)
    let result = stream(frames: 60, over: &link, pacer: &pacer)
    { _ in
        (62_500, false)
    }
    let behind = try #require(result.firstBehind)
    #expect(behind.lagMicros < 250_000, "first behind with \(behind.lagMicros) us of lag")
    #expect(pacer.deliveryRateIsLinkLimited)
    #expect(pacer.deliveryRateBytesPerSecond > 800_000 && pacer.deliveryRateBytesPerSecond < 1_200_000)
}

@Test func measuredRateExpiresAfterASecond()
{
    var pacer = ClientPacer(maximumLagMicros: 250_000)
    _ = pacer.decide(isKeyframe: true, nowMicros: 0)
    pacer.recordSent(100_000, nowMicros: 0)
    pacer.recordAcknowledged(total: 10_000, nowMicros: 50_000)
    pacer.recordAcknowledged(total: 20_000, nowMicros: 150_000)
    #expect(pacer.drainTimeMicros(nowMicros: 150_000) != nil)
    #expect(pacer.drainTimeMicros(nowMicros: 1_150_000) != nil)
    #expect(pacer.drainTimeMicros(nowMicros: 1_150_001) == nil)
}

@Test func keyframeRequestThatCrossedAKeyframeIsIgnored()
{
    var pacer = ClientPacer()
    //Hello and config go first, then the keyframe starts at byte 300
    pacer.recordSent(300, nowMicros: 0)
    let keyframe = pacer.decide(isKeyframe: true, nowMicros: 0)
    #expect(keyframe == .send)
    #expect(pacer.lastKeyframeStartOffset == 300)
    pacer.recordSent(50_000, nowMicros: 0)

    //Asked after reading only 250 bytes so it hasn't reached the keyframe yet, and that keyframe answers it
    let beforeKeyframe = pacer.receiverRequestedKeyframe(consumedBytes: 250)
    #expect(!beforeKeyframe)
    let atKeyframeStart = pacer.receiverRequestedKeyframe(consumedBytes: 300)
    #expect(!atKeyframeStart)
    #expect(!pacer.waitingForKeyframe)
    let next = pacer.decide(isKeyframe: false, nowMicros: 16_000)
    #expect(next == .send)

    //Asked after reading into the keyframe so its decoder really did break
    let insideKeyframe = pacer.receiverRequestedKeyframe(consumedBytes: 301)
    #expect(insideKeyframe)
    #expect(pacer.waitingForKeyframe)
}

@Test func keyframeRequestWithoutPositionIsAlwaysHonoured()
{
    var pacer = ClientPacer()
    //Before any keyframe has gone out the position can't rule anything out
    let beforeAnyKeyframe = pacer.receiverRequestedKeyframe(consumedBytes: 0)
    #expect(beforeAnyKeyframe)
    _ = pacer.decide(isKeyframe: true, nowMicros: 0)
    pacer.recordSent(1_000, nowMicros: 0)
    #expect(!pacer.waitingForKeyframe)
    let noPosition = pacer.receiverRequestedKeyframe(consumedBytes: nil)
    #expect(noPosition)
    #expect(pacer.waitingForKeyframe)
}

@Test func byteLimitIsASafetyNet()
{
    var pacer = ClientPacer(maximumLagMicros: 10_000_000, maximumBytesInFlight: 1000)
    let first = pacer.decide(isKeyframe: true, nowMicros: 0)
    #expect(first == .send)
    pacer.recordSent(1200, nowMicros: 0)
    let next = pacer.decide(isKeyframe: false, nowMicros: 1000)
    #expect(next == .drop)
}

@Test func acknowledgementsNeverGoBackwardsOrPastSent()
{
    var pacer = ClientPacer()
    pacer.recordSent(100, nowMicros: 0)
    pacer.recordAcknowledged(total: 80, nowMicros: 1)
    pacer.recordAcknowledged(total: 50, nowMicros: 2)
    #expect(pacer.bytesAcknowledged == 80)
    pacer.recordAcknowledged(total: 5000, nowMicros: 3)
    #expect(pacer.bytesAcknowledged == 100)
    #expect(pacer.bytesInFlight == 0)
    #expect(pacer.lagMicros(nowMicros: 1_000_000) == 0)
}

@Test func receiverRequestStopsOrdinaryFrames()
{
    var pacer = ClientPacer()
    let first = pacer.decide(isKeyframe: true, nowMicros: 0)
    #expect(first == .send)
    pacer.requireKeyframe()
    let ordinary = pacer.decide(isKeyframe: false, nowMicros: 1)
    #expect(ordinary == .drop)
    let keyframe = pacer.decide(isKeyframe: true, nowMicros: 2)
    #expect(keyframe == .send)
}

@Test func keyframeLimiterSpacesOutForcedKeyframes()
{
    var limiter = KeyframeRequestLimiter(minimumIntervalMicros: 500_000)
    let first = limiter.allow(nowMicros: 1_000_000)
    #expect(first)
    let tooSoon = limiter.allow(nowMicros: 1_200_000)
    #expect(!tooSoon)
    let later = limiter.allow(nowMicros: 1_500_000)
    #expect(later)
}

@Test func keyframeLimiterCanBeAskedWithoutUsingItUp()
{
    var limiter = KeyframeRequestLimiter(minimumIntervalMicros: 500_000)
    #expect(limiter.wouldAllow(nowMicros: 0))
    //Just checking doesn't count as forcing one
    #expect(limiter.wouldAllow(nowMicros: 0))
    let first = limiter.allow(nowMicros: 0)
    #expect(first)
    #expect(!limiter.wouldAllow(nowMicros: 499_999))
    #expect(limiter.wouldAllow(nowMicros: 500_000))
}

@Test func hostAndPortParsing()
{
    #expect(StrastNetwork.parseHostAndPort("127.0.0.1:5000")! == ("127.0.0.1", 5000))
    #expect(StrastNetwork.parseHostAndPort("macbook-air.local")! == ("macbook-air.local", StrastProtocol.defaultPort))
    #expect(StrastNetwork.parseHostAndPort("[::1]:6000")! == ("::1", 6000))
    #expect(StrastNetwork.parseHostAndPort("fe80::1")! == ("fe80::1", StrastProtocol.defaultPort))
    #expect(StrastNetwork.parseHostAndPort("host:0") == nil)
    #expect(StrastNetwork.parseHostAndPort("host:99999") == nil)
    #expect(StrastNetwork.parseHostAndPort("") == nil)
    #expect(StrastNetwork.parseHostAndPort("[::1") == nil)
}
