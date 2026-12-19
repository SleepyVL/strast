import Foundation
import StrastCore

//Command line options for strast-send
struct SenderOptions
{
    var displayNumber: Int?
    var listDisplays = false
    var frameRate = 60
    var bitrateMbps = 30.0
    var port = StrastProtocol.defaultPort
    var serviceName = DeviceInfo.name
    var advertise = true
    var testPattern = false
    var testPatternWidth = 1920
    var testPatternHeight = 1080
    var showCursor = true
    var keyframeInterval = 2.0
    var maximumLagMilliseconds = 250 //How far behind a receiver can fall before its frames get dropped
    var preferLowLatency = true
    var showHelp = false

    static let usage = """
    strast-send: mirrors this Mac's screen to Strast receivers on the network.

    Usage: strast-send [options]

      --display N           which display to capture (see --list-displays), default the main one
      --list-displays       print the displays and exit
      --fps N               frames per second cap, default 60
      --bitrate MBPS        video bitrate in megabits per second, default 30
      --port N              TCP port to listen on, default \(StrastProtocol.defaultPort) (0 picks a free one)
      --name NAME           name to advertise over Bonjour, default this Mac's name
      --no-bonjour          don't advertise; receivers must use --host
      --no-cursor           hide the mouse pointer in the stream
      --keyframe-interval S seconds between automatic keyframes, default 2
      --max-lag MS          drop frames for a receiver more than this far behind, default 250
      --no-low-latency      use VideoToolbox's normal rate control instead of low-latency mode
      --test-pattern        stream moving test frames instead of the screen (no permission needed)
      --size WxH            test pattern size, default 1920x1080
      --help                show this help
    """

    var bitrate: Int
    {
        Int(bitrateMbps * 1_000_000)
    }

    var maximumLagMicros: Int64
    {
        Int64(maximumLagMilliseconds) * 1000
    }

    static func parse(_ arguments: [String]) throws -> SenderOptions
    {
        var options = SenderOptions()
        var list = ArgumentList(arguments)
        while let argument = list.next()
        {
            switch argument
            {
            case "--display":
                options.displayNumber = try list.intValue(for: argument, in: 1 ... 64)
            case "--list-displays":
                options.listDisplays = true
            case "--fps":
                options.frameRate = try list.intValue(for: argument, in: 1 ... 120)
            case "--bitrate":
                options.bitrateMbps = try list.doubleValue(for: argument, in: 1 ... 500)
            case "--port":
                options.port = UInt16(try list.intValue(for: argument, in: 0 ... 65535))
            case "--name":
                options.serviceName = try list.value(for: argument)
            case "--no-bonjour":
                options.advertise = false
            case "--no-cursor":
                options.showCursor = false
            case "--keyframe-interval":
                options.keyframeInterval = try list.doubleValue(for: argument, in: 0.25 ... 60)
            case "--max-lag":
                options.maximumLagMilliseconds = try list.intValue(for: argument, in: 20 ... 10_000)
            case "--no-low-latency":
                options.preferLowLatency = false
            case "--test-pattern":
                options.testPattern = true
            case "--size":
                let text = try list.value(for: argument)
                let parts = text.lowercased().split(separator: "x").compactMap { Int($0) }
                guard parts.count == 2, (16 ... 8192).contains(parts[0]), (16 ... 8192).contains(parts[1]) else
                {
                    throw ArgumentError("--size wants WIDTHxHEIGHT, like 1920x1080")
                }
                options.testPatternWidth = parts[0]
                options.testPatternHeight = parts[1]
            case "--help", "-h":
                options.showHelp = true
            default:
                throw ArgumentError("unknown option \(argument)")
            }
        }
        return options
    }
}
