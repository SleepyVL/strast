import Foundation

struct ByteWriter //Writes big-endian numbers and bytes into a Data
{
    private(set) var data: Data

    init(capacity: Int)
    {
        data = Data()
        data.reserveCapacity(capacity)
    }

    mutating func write<T: FixedWidthInteger>(_ value: T)
    {
        withUnsafeBytes(of: value.bigEndian) //Apple chips are little-endian so this flips the bytes
        { bytes in
            data.append(contentsOf: bytes)
        }
    }

    mutating func write(_ bytes: Data)
    {
        data.append(bytes)
    }

    //2 byte length then the UTF-8 bytes, capped so a long name can't bloat every hello
    mutating func writeString(_ text: String, maximumBytes: Int = 255)
    {
        let utf8 = Array(text.utf8.prefix(maximumBytes))
        write(UInt16(utf8.count))
        data.append(contentsOf: utf8)
    }

    //Fills in the length once the payload size is known
    mutating func patch(_ value: UInt32, at offset: Int)
    {
        let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
        let start = data.startIndex + offset
        data.replaceSubrange(start ..< start + 4, with: bytes)
    }
}

struct ByteReader //Reads big-endian numbers and bytes out of a Data, front to back
{
    private let data: Data
    private var offset: Data.Index
    private let messageType: MessageType

    init(_ data: Data, type: MessageType)
    {
        self.data = data
        self.offset = data.startIndex
        self.messageType = type
    }

    var remainingCount: Int
    {
        data.endIndex - offset
    }

    mutating func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T
    {
        let size = MemoryLayout<T>.size
        guard remainingCount >= size else
        {
            throw ProtocolError.truncated(messageType)
        }
        var value: UInt64 = 0 //Built one byte at a time, most significant first
        for byte in data[offset ..< offset + size]
        {
            value = (value << 8) | UInt64(byte)
        }
        offset += size
        return T(truncatingIfNeeded: value)
    }

    mutating func readBytes(_ count: Int) throws -> Data
    {
        guard count >= 0, remainingCount >= count else
        {
            throw ProtocolError.truncated(messageType)
        }
        let bytes = data.subdata(in: offset ..< offset + count)
        offset += count
        return bytes
    }

    mutating func readRemaining() -> Data
    {
        let bytes = data.subdata(in: offset ..< data.endIndex)
        offset = data.endIndex
        return bytes
    }

    mutating func readString() throws -> String
    {
        let count = Int(try read(UInt16.self))
        let bytes = try readBytes(count)
        return String(decoding: bytes, as: UTF8.self) //Never fails, bad UTF-8 just becomes replacement characters
    }
}

extension Message
{
    public var typeByte: UInt8
    {
        switch self
        {
        case .hello:
            return MessageType.hello.rawValue
        case .config:
            return MessageType.config.rawValue
        case .frame:
            return MessageType.frame.rawValue
        case .requestKeyframe:
            return MessageType.requestKeyframe.rawValue
        case .acknowledge:
            return MessageType.acknowledge.rawValue
        case .unknown(let type, _):
            return type
        }
    }

    public func encoded() -> Data //The full message with its header
    {
        var estimate = 64
        if case .frame(let frame) = self
        {
            estimate += frame.data.count
        }
        var writer = ByteWriter(capacity: StrastProtocol.headerSize + estimate)
        writer.write(UInt32(0)) //Placeholder length, filled in at the end so the payload is only built once
        writer.write(typeByte)

        switch self
        {
        case .hello(let hello):
            writer.write(hello.version)
            writer.write(hello.role.rawValue)
            writer.write(hello.displayWidth)
            writer.write(hello.displayHeight)
            writer.writeString(hello.deviceName)

        case .config(let config):
            writer.write(config.codec.rawValue)
            writer.write(config.width)
            writer.write(config.height)
            writer.write(config.nalLengthSize)
            writer.write(UInt8(clamping: config.parameterSets.count))
            for set in config.parameterSets.prefix(255)
            {
                writer.write(UInt16(clamping: set.count))
                writer.write(set.prefix(Int(UInt16.max)))
            }

        case .frame(let frame):
            writer.write(frame.sequence)
            writer.write(UInt8(frame.isKeyframe ? 1 : 0)) //Bit 0 is keyframe, the rest are spare
            writer.write(frame.presentationTimeMicros)
            writer.write(frame.data)

        case .requestKeyframe(let consumedBytes):
            if let consumedBytes
            {
                writer.write(consumedBytes)
            }

        case .acknowledge(let bytesReceived):
            writer.write(bytesReceived)

        case .unknown(_, let payload):
            writer.write(payload)
        }

        let payloadLength = writer.data.count - StrastProtocol.headerSize
        writer.patch(UInt32(payloadLength), at: 0)
        return writer.data
    }

    //Turns a payload back into a message, MessageDecoder has already read the header
    public static func decode(type: UInt8, payload: Data) throws -> Message
    {
        guard let known = MessageType(rawValue: type) else
        {
            return .unknown(type: type, payload: payload)
        }
        var reader = ByteReader(payload, type: known)

        switch known
        {
        case .hello:
            let version = try reader.read(UInt16.self)
            let roleByte = try reader.read(UInt8.self)
            guard let role = PeerRole(rawValue: roleByte) else
            {
                throw ProtocolError.invalidValue("unknown role \(roleByte)")
            }
            let width = try reader.read(UInt32.self)
            let height = try reader.read(UInt32.self)
            let name = try reader.readString()
            return .hello(Hello(version: version, role: role, deviceName: name, displayWidth: Int(width), displayHeight: Int(height)))

        case .config:
            let codecValue = try reader.read(UInt32.self)
            guard let codec = VideoCodec(rawValue: codecValue) else
            {
                throw ProtocolError.invalidValue("unknown codec \(String(codecValue, radix: 16))")
            }
            let width = try reader.read(UInt32.self)
            let height = try reader.read(UInt32.self)
            let nalLengthSize = try reader.read(UInt8.self)
            let count = try reader.read(UInt8.self)
            var sets: [Data] = []
            for _ in 0 ..< count
            {
                let length = Int(try reader.read(UInt16.self))
                sets.append(try reader.readBytes(length))
            }
            return .config(StreamConfig(codec: codec, width: Int(width), height: Int(height), nalLengthSize: Int(nalLengthSize), parameterSets: sets))

        case .frame:
            let sequence = try reader.read(UInt32.self)
            let flags = try reader.read(UInt8.self)
            let presentationTime = try reader.read(Int64.self)
            let data = reader.readRemaining()
            return .frame(FrameMessage(sequence: sequence, isKeyframe: flags & 1 != 0, presentationTimeMicros: presentationTime, data: data))

        case .requestKeyframe:
            if reader.remainingCount >= 8 //Older receivers send no position, that means unknown not 0
            {
                return .requestKeyframe(consumedBytes: try reader.read(UInt64.self))
            }
            return .requestKeyframe(consumedBytes: nil)

        case .acknowledge:
            return .acknowledge(bytesReceived: try reader.read(UInt64.self))
        }
    }
}

//Cuts the TCP stream back into whole messages. A chunk might be half a message or three and a bit,
//so leftover bytes are kept until the rest arrives
public struct MessageDecoder
{
    private var buffer = Data()
    private var readOffset = 0 //Moving an offset is cheaper than deleting bytes off the front every time
    public private(set) var bytesConsumed: UInt64 = 0 //What the receiver sends back in its acknowledge
    public let maximumPayloadSize: Int //The sender uses a much lower limit than receivers

    public init(maximumPayloadSize: Int = StrastProtocol.maximumPayloadSize)
    {
        self.maximumPayloadSize = maximumPayloadSize
    }

    public var bufferedByteCount: Int
    {
        buffer.count - readOffset
    }

    public mutating func append(_ chunk: Data)
    {
        buffer.append(chunk)
    }

    //Returns nil if more bytes are needed, throws if the stream is corrupt
    public mutating func next() throws -> Message?
    {
        let available = buffer.count - readOffset
        guard available >= StrastProtocol.headerSize else
        {
            compact()
            return nil
        }

        let start = buffer.startIndex + readOffset
        var length = 0
        for byte in buffer[start ..< start + 4]
        {
            length = (length << 8) | Int(byte)
        }
        guard length <= maximumPayloadSize else //Checked straight away instead of after buffering all of it
        {
            throw ProtocolError.payloadTooLarge(length, limit: maximumPayloadSize)
        }
        guard available >= StrastProtocol.headerSize + length else
        {
            compact() //Header's here but the rest isn't yet
            return nil
        }

        let type = buffer[start + 4]
        let payloadStart = start + StrastProtocol.headerSize
        let payload = buffer.subdata(in: payloadStart ..< payloadStart + length)
        readOffset += StrastProtocol.headerSize + length
        bytesConsumed += UInt64(StrastProtocol.headerSize + length)
        return try Message.decode(type: type, payload: payload)
    }

    //Drops bytes already read so the buffer doesn't grow forever
    private mutating func compact()
    {
        if readOffset == 0
        {
            return
        }
        if readOffset >= buffer.count
        {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        else if readOffset >= 256 * 1024
        {
            buffer.removeSubrange(buffer.startIndex ..< buffer.startIndex + readOffset)
            readOffset = 0
        }
    }
}
