import Foundation
import StrastCore

//Command line options for strast-receive
struct ReceiverOptions
{
    var host: (String, UInt16)?
    var senderName: String?
    var fill = false
    var windowed = false
    var screenNumber: Int?
    var headless = false
    var frameTarget = 120
    var timeoutSeconds = 30.0
    var deviceName = DeviceInfo.name
    var throttleMbps = 0.0
    var showHelp = false

    static let usage = """
    strast-receive: shows a Strast stream from another Mac, fullscreen.

    Usage: strast-receive [options]

      --host ADDRESS[:PORT]  connect to this sender instead of finding one with Bonjour
      --sender NAME          with Bonjour, only connect to the sender with this name
      --fill                 fill the screen and crop the edges, instead of fitting the whole picture
      --windowed             stay in a window instead of going fullscreen
      --screen N             which screen to go fullscreen on (1 is the main one)
      --name NAME            the name this receiver gives the sender, default this Mac's name
      --headless             no window: decode in the background and print stats (for tests)
      --frames N             with --headless, exit 0 after decoding N frames, default 120
      --timeout S            with --headless, exit 1 if that takes longer than S seconds, default 30
      --throttle MBPS        testing only: read no faster than this, to act like a poor network link
      --help                 show this help

    In the window: Control-Command-F toggles fullscreen, F toggles fit and fill, Command-Q quits.
    """

    var target: ReceiverClient.Target
    {
        if let host
        {
            return .host(host.0, host.1)
        }
        return .discover(senderName: senderName)
    }

    static func parse(_ arguments: [String]) throws -> ReceiverOptions
    {
        var options = ReceiverOptions()
        var list = ArgumentList(arguments)
        while let argument = list.next()
        {
            switch argument
            {
            case "--host":
                let text = try list.value(for: argument)
                guard let parsed = StrastNetwork.parseHostAndPort(text) else
                {
                    throw ArgumentError("--host wants an address like 192.168.1.20:\(StrastProtocol.defaultPort), got \"\(text)\"")
                }
                options.host = (parsed.host, parsed.port)
            case "--sender":
                options.senderName = try list.value(for: argument)
            case "--fill":
                options.fill = true
            case "--windowed":
                options.windowed = true
            case "--screen":
                options.screenNumber = try list.intValue(for: argument, in: 1 ... 16)
            case "--name":
                options.deviceName = try list.value(for: argument)
            case "--headless":
                options.headless = true
            case "--frames":
                options.frameTarget = try list.intValue(for: argument, in: 1 ... 1_000_000)
            case "--timeout":
                options.timeoutSeconds = try list.doubleValue(for: argument, in: 1 ... 86_400)
            case "--throttle":
                options.throttleMbps = try list.doubleValue(for: argument, in: 0.1 ... 1000)
            case "--help", "-h":
                options.showHelp = true
            default:
                throw ArgumentError("unknown option \(argument)")
            }
        }
        return options
    }
}
