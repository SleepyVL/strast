import Foundation

//TCP doesn't say where one message ends so each one starts with a 4 byte big-endian length and a 1 byte type
public enum StrastProtocol
{
    public static let version: UInt16 = 1 //Bump this if older apps can't read the new format

    //Bonjour name the sender advertises, iOS blocks the browse unless it's in NSBonjourServices
    public static let serviceType = "_strast._tcp"

    public static let defaultPort: UInt16 = 47420 //Only matters when typing an address by hand

    public static let headerSize = 5 //4 bytes of length plus 1 byte of type

    //Stops a bad length making us buffer gigabytes, a 4K keyframe is only a few MB
    public static let maximumPayloadSize = 32 * 1024 * 1024

    //Receivers only send tiny messages (hello is under 300 bytes) so anything bigger is a mistake
    public static let maximumReceiverPayloadSize = 4 * 1024
}

//The type byte. Never change these numbers, new messages get new ones
public enum MessageType: UInt8, Sendable
{
    case hello = 1
    case config = 2
    case frame = 3
    case requestKeyframe = 4
    case acknowledge = 5
}

public enum PeerRole: UInt8, Sendable //Which end a hello came from
{
    case sender = 1
    case receiver = 2
}

//Stored as a FourCC, four letters packed into 32 bits like Apple uses
public enum VideoCodec: UInt32, Sendable
{
    case h264 = 0x6176_6331 //"avc1"
}

public struct Hello: Equatable, Sendable //First message each side sends
{
    public var version: UInt16
    public var role: PeerRole
    public var deviceName: String
    public var displayWidth: UInt32 //Screen size, only used in logs for now
    public var displayHeight: UInt32

    public init(version: UInt16 = StrastProtocol.version, role: PeerRole, deviceName: String, displayWidth: Int, displayHeight: Int)
    {
        self.version = version
        self.role = role
        self.deviceName = deviceName
        self.displayWidth = UInt32(clamping: displayWidth)
        self.displayHeight = UInt32(clamping: displayHeight)
    }
}

//Tells the receiver how to set up its decoder. SPS and PPS are H.264's instruction sheet (size, profile, settings)
//without them the frames are just noise
public struct StreamConfig: Equatable, Sendable
{
    public var codec: VideoCodec
    public var width: UInt32
    public var height: UInt32
    public var nalLengthSize: UInt8 //Size of each NAL unit's length prefix, VideoToolbox uses 4
    public var parameterSets: [Data]

    public init(codec: VideoCodec = .h264, width: Int, height: Int, nalLengthSize: Int = 4, parameterSets: [Data])
    {
        self.codec = codec
        self.width = UInt32(clamping: width)
        self.height = UInt32(clamping: height)
        self.nalLengthSize = UInt8(clamping: nalLengthSize)
        self.parameterSets = parameterSets
    }
}

//A keyframe is a whole picture, the rest only store changes so if one is lost it's wrong until the next keyframe
//data is NAL units (H.264 packets) each with a 4 byte length in front, how VideoToolbox gives and wants it
public struct FrameMessage: Equatable, Sendable
{
    public var sequence: UInt32 //Gaps are normal, frames get dropped to keep latency down
    public var isKeyframe: Bool
    public var presentationTimeMicros: Int64 //Capture time on the sender's clock, only comparable on the same machine
    public var data: Data

    public init(sequence: UInt32, isKeyframe: Bool, presentationTimeMicros: Int64, data: Data)
    {
        self.sequence = sequence
        self.isKeyframe = isKeyframe
        self.presentationTimeMicros = presentationTimeMicros
        self.data = data
    }
}

public enum ProtocolError: Error, Equatable, CustomStringConvertible
{
    case truncated(MessageType)
    case payloadTooLarge(Int, limit: Int)
    case invalidValue(String)

    public var description: String
    {
        switch self
        {
        case .truncated(let type):
            return "a \(type) message was shorter than its fields need"
        case .payloadTooLarge(let size, let limit):
            return "a message claimed to be \(size) bytes, over the \(limit) byte limit"
        case .invalidValue(let detail):
            return "invalid value: \(detail)"
        }
    }
}

public enum Message: Equatable, Sendable //Every kind of message decoded into Swift values
{
    case hello(Hello)
    case config(StreamConfig)
    case frame(FrameMessage)
    case requestKeyframe(consumedBytes: UInt64?) //Bytes the receiver had read when it asked, nil if it didn't say
    case acknowledge(bytesReceived: UInt64) //Bytes read so far, lets the sender see how much is still in the network
    case unknown(type: UInt8, payload: Data) //Older receivers skip types they don't know
}
