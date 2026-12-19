import Foundation
import Testing
@testable import StrastCore

private let sampleMessages: [Message] = [
    .hello(Hello(role: .receiver, deviceName: "Stewart's iPad", displayWidth: 2752, displayHeight: 2064)),
    .config(StreamConfig(width: 3024, height: 1964, parameterSets: [Data([0x67, 0x64, 0x00, 0x33]), Data([0x68, 0xEE, 0x3C, 0x80])])),
    .frame(FrameMessage(sequence: 1, isKeyframe: true, presentationTimeMicros: 123_456_789, data: Data((0 ..< 5000).map { UInt8($0 % 251) }))),
    .frame(FrameMessage(sequence: 2, isKeyframe: false, presentationTimeMicros: -5, data: Data([1, 2, 3]))),
    .requestKeyframe(consumedBytes: nil),
    .requestKeyframe(consumedBytes: 1_234_567),
    .acknowledge(bytesReceived: 0x0123_4567_89AB_CDEF),
    .unknown(type: 200, payload: Data([9, 9, 9])),
]

private func decodeAll(_ chunks: [Data]) throws -> [Message]
{
    var decoder = MessageDecoder()
    var messages: [Message] = []
    for chunk in chunks
    {
        decoder.append(chunk)
        while let message = try decoder.next()
        {
            messages.append(message)
        }
    }
    return messages
}

@Test func eachMessageRoundTrips() throws
{
    for message in sampleMessages
    {
        let decoded = try decodeAll([message.encoded()])
        #expect(decoded == [message])
    }
}

@Test func headerIsBigEndianLengthThenType() throws
{
    let bytes = Message.acknowledge(bytesReceived: 1).encoded()
    #expect(bytes.count == StrastProtocol.headerSize + 8)
    #expect(Array(bytes.prefix(5)) == [0, 0, 0, 8, MessageType.acknowledge.rawValue])
    #expect(bytes.last == 1)
}

@Test func severalMessagesInOneChunk() throws
{
    let stream = sampleMessages.reduce(Data()) { $0 + $1.encoded() }
    let decoded = try decodeAll([stream])
    #expect(decoded == sampleMessages)
}

@Test func oneByteAtATime() throws
{
    let stream = sampleMessages.reduce(Data()) { $0 + $1.encoded() }
    let chunks = stream.map { Data([$0]) }
    let decoded = try decodeAll(chunks)
    #expect(decoded == sampleMessages)
}

@Test func splitAtEveryPossiblePoint() throws
{
    let stream = sampleMessages.reduce(Data()) { $0 + $1.encoded() }
    for cut in 0 ... stream.count //Cut into two at every byte, even inside headers
    {
        let decoded = try decodeAll([stream.prefix(cut), stream.dropFirst(cut)])
        #expect(decoded == sampleMessages, "cut at \(cut)")
    }
}

@Test func randomChunkSizes() throws
{
    let stream = (0 ..< 20).reduce(Data()) { data, _ in data + sampleMessages.reduce(Data()) { $0 + $1.encoded() } }
    for _ in 0 ..< 50
    {
        var chunks: [Data] = []
        var index = 0
        while index < stream.count
        {
            let size = Int.random(in: 1 ... 9000)
            chunks.append(stream.subdata(in: index ..< min(stream.count, index + size)))
            index += size
        }
        let decoded = try decodeAll(chunks)
        #expect(decoded.count == sampleMessages.count * 20)
    }
}

@Test func bytesConsumedCountsWholeMessagesOnly() throws
{
    let first = Message.requestKeyframe(consumedBytes: nil).encoded()
    let second = Message.acknowledge(bytesReceived: 7).encoded()
    var decoder = MessageDecoder()
    decoder.append(first + second.prefix(3))
    _ = try decoder.next()
    #expect(try decoder.next() == nil)
    #expect(decoder.bytesConsumed == UInt64(first.count))
    #expect(decoder.bufferedByteCount == 3)
    decoder.append(second.dropFirst(3))
    _ = try decoder.next()
    #expect(decoder.bytesConsumed == UInt64(first.count + second.count))
}

@Test func oversizedLengthIsRejected()
{
    var decoder = MessageDecoder()
    decoder.append(Data([0xFF, 0xFF, 0xFF, 0xFF, MessageType.frame.rawValue]))
    #expect(throws: ProtocolError.self)
    {
        _ = try decoder.next()
    }
}

@Test func smallerLimitRejectsOversizedHeaderStraightAway()
{
    //A header claiming 5000 bytes should fail as soon as the header is in
    var decoder = MessageDecoder(maximumPayloadSize: 4 * 1024)
    decoder.append(Data([0, 0, 0x13, 0x88, MessageType.hello.rawValue]))
    #expect(throws: ProtocolError.payloadTooLarge(5000, limit: 4 * 1024))
    {
        _ = try decoder.next()
    }
}

@Test func smallerLimitStillAcceptsReceiverMessages() throws
{
    var decoder = MessageDecoder(maximumPayloadSize: StrastProtocol.maximumReceiverPayloadSize)
    let messages: [Message] = [
        .hello(Hello(role: .receiver, deviceName: String(repeating: "n", count: 1000), displayWidth: 2752, displayHeight: 2064)),
        .acknowledge(bytesReceived: 99),
        .requestKeyframe(consumedBytes: 42),
    ]
    decoder.append(messages.reduce(Data()) { $0 + $1.encoded() })
    var count = 0
    while try decoder.next() != nil
    {
        count += 1
    }
    #expect(count == messages.count)
}

@Test func keyframeRequestWithoutPositionMeansUnknown() throws
{
    //An empty one from an older receiver must mean no position, not 0
    let empty = Data([0, 0, 0, 0, MessageType.requestKeyframe.rawValue])
    let decoded = try decodeAll([empty])
    #expect(decoded == [.requestKeyframe(consumedBytes: nil)])
    #expect(Message.requestKeyframe(consumedBytes: nil).encoded() == empty)
    #expect(Message.requestKeyframe(consumedBytes: 7).encoded().count == StrastProtocol.headerSize + 8)
}

@Test func truncatedPayloadIsRejected()
{
    var decoder = MessageDecoder()
    decoder.append(Data([0, 0, 0, 2, MessageType.hello.rawValue, 0, 1])) //Hello with only 2 bytes of payload
    #expect(throws: ProtocolError.self)
    {
        _ = try decoder.next()
    }
}

@Test func longNamesAreCapped() throws
{
    let long = String(repeating: "a", count: 1000)
    let decoded = try decodeAll([Message.hello(Hello(role: .sender, deviceName: long, displayWidth: 1, displayHeight: 1)).encoded()])
    guard case .hello(let hello) = decoded.first else
    {
        Issue.record("expected a hello")
        return
    }
    #expect(hello.deviceName.utf8.count == 255)
}
