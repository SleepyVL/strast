import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import StrastCore

//Encodes test frames with the real encoder, sends them through the wire format and decodes them like the apps do

private final class Collector<T>: @unchecked Sendable
{
    private let lock = NSLock()
    private var storage: [T] = []

    func add(_ item: T)
    {
        lock.lock()
        storage.append(item)
        lock.unlock()
    }

    var items: [T]
    {
        lock.lock()
        defer
        {
            lock.unlock()
        }
        return storage
    }
}

private func encodeFrames(count: Int, width: Int, height: Int, forceKeyframeAt: Set<Int> = []) throws -> [EncodedFrame]
{
    let collector = Collector<EncodedFrame>()
    let encoder = try H264Encoder(settings: .init(width: width, height: height, frameRate: 60, bitrate: 8_000_000))
    { frame in
        collector.add(frame)
    }
    let source = TestPatternSource(width: width, height: height)
    for index in 0 ..< count
    {
        let buffer = try #require(source.makeFrame(index: index))
        encoder.encode(buffer, presentationTimeMicros: Int64(index) * 16_667, forceKeyframe: forceKeyframeAt.contains(index))
    }
    encoder.flush()
    encoder.invalidate()
    return collector.items
}

@Test func encoderProducesKeyframeWithParameterSets() throws
{
    let frames = try encodeFrames(count: 10, width: 640, height: 360)
    #expect(frames.count == 10)
    let first = try #require(frames.first)
    #expect(first.isKeyframe)
    #expect(first.parameterSets.count >= 2) //An SPS and a PPS
    #expect(first.nalLengthSize == 4)
    //No reordering so frames come out in the order they went in
    let times = frames.map(\.presentationTimeMicros)
    #expect(times == times.sorted())
    //Frames after the first are smaller changes-only frames
    #expect(frames.dropFirst().allSatisfy { !$0.isKeyframe })
}

@Test func forcedKeyframeArrivesWhenAsked() throws
{
    let frames = try encodeFrames(count: 12, width: 640, height: 360, forceKeyframeAt: [6])
    #expect(frames.count == 12)
    #expect(frames[6].isKeyframe)
}

@Test func encodeSendDecodeRoundTrip() throws
{
    let width = 1280
    let height = 720
    let frames = try encodeFrames(count: 30, width: width, height: height)
    #expect(frames.count == 30)

    //Sends everything as one byte stream cut into 1500 byte chunks like network packets
    var stream = Message.config(frames[0].config).encoded()
    for (index, frame) in frames.enumerated()
    {
        stream += Message.frame(FrameMessage(sequence: UInt32(index), isKeyframe: frame.isKeyframe, presentationTimeMicros: frame.presentationTimeMicros, data: frame.data)).encoded()
    }
    var decoder = MessageDecoder()
    var received: [Message] = []
    var offset = 0
    while offset < stream.count
    {
        decoder.append(stream.subdata(in: offset ..< min(stream.count, offset + 1500)))
        offset += 1500
        while let message = try decoder.next()
        {
            received.append(message)
        }
    }
    #expect(received.count == 31)

    guard case .config(let config) = received[0] else
    {
        Issue.record("first message should be the config")
        return
    }
    #expect(config.width == UInt32(width))
    #expect(config.height == UInt32(height))

    let format = try SampleBufferBuilder.formatDescription(for: config)
    let dimensions = CMVideoFormatDescriptionGetDimensions(format)
    #expect(dimensions.width == Int32(width))
    #expect(dimensions.height == Int32(height))

    let pictures = Collector<(CVPixelBuffer, Int64)>()
    let failures = Collector<OSStatus>()
    let videoDecoder = H264Decoder(formatDescription: format, output: { pictures.add(($0, $1)) }, failure: { failures.add($0) })
    try videoDecoder.start()
    for message in received.dropFirst()
    {
        guard case .frame(let frame) = message else
        {
            Issue.record("expected only frames after the config")
            continue
        }
        let sample = try SampleBufferBuilder.sampleBuffer(for: frame, format: format)
        #expect(SampleBufferBuilder.isKeyframe(sample) == frame.isKeyframe)
        try videoDecoder.decode(sample)
    }
    videoDecoder.finish()
    videoDecoder.invalidate()

    #expect(failures.items.isEmpty)
    let decoded = pictures.items
    #expect(decoded.count == 30)

    //Checks it's really our pattern, at frame 10 the bar is at x = 120 and bright and the left edge is dark
    let frame10 = try #require(decoded.first { $0.1 == 10 * 16_667 }?.0)
    #expect(CVPixelBufferGetWidth(frame10) == width)
    #expect(CVPixelBufferGetHeight(frame10) == height)
    let bar = PixelBufferInspector.averageLuma(of: frame10, x: 124, y: 300, width: 30, height: 40)
    let edge = PixelBufferInspector.averageLuma(of: frame10, x: 0, y: 300, width: 8, height: 40)
    #expect(bar > 200, "bar luma \(bar)")
    #expect(edge < 50, "edge luma \(edge)")
}

@Test func badConfigIsRejected()
{
    #expect(throws: VideoError.self)
    {
        _ = try SampleBufferBuilder.formatDescription(for: StreamConfig(width: 10, height: 10, parameterSets: [Data([1])]))
    }
}

@Test func displayFeederSkipsFramesUntilKeyframe() throws
{
    let frames = try encodeFrames(count: 4, width: 320, height: 240)
    let format = try SampleBufferBuilder.formatDescription(for: frames[0].config)
    let feeder = DisplayLayerFeeder(layer: AVSampleBufferDisplayLayer())
    func sample(_ frame: EncodedFrame) throws -> CMSampleBuffer
    {
        try SampleBufferBuilder.sampleBuffer(for: FrameMessage(sequence: 0, isKeyframe: frame.isKeyframe, presentationTimeMicros: frame.presentationTimeMicros, data: frame.data), format: format)
    }
    #expect(!feeder.enqueue(try sample(frames[1]), isKeyframe: false))
    #expect(feeder.enqueue(try sample(frames[0]), isKeyframe: true))
    #expect(feeder.enqueue(try sample(frames[1]), isKeyframe: false))
    #expect(feeder.framesEnqueued == 2)
}
