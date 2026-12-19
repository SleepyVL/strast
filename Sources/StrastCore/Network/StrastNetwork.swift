import Foundation
import Network

public enum StrastNetwork //Network settings shared by the sender and receivers
{
    //TCP tuned for live video instead of downloads
    public static func tcpParameters() -> NWParameters
    {
        let tcp = NWProtocolTCP.Options()

        tcp.noDelay = true //Turns off Nagle's algorithm, which holds small writes back to glue them together

        //A still screen sends no frames so a dead connection just looks quiet
        //Keepalive pokes after 2 seconds and gives up after 3 misses, so we notice in about 5
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3

        tcp.connectionTimeout = 5 //Default is over a minute, this lets the retry loop go again sooner

        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .interactiveVideo //Puts us in the Wi-Fi video queue, ahead of downloads
        return parameters
    }

    //Splits "192.168.1.20:47420", "[::1]:47420" or "mac.local" into a host and port
    public static func parseHostAndPort(_ text: String) -> (host: String, port: UInt16)?
    {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else
        {
            return nil
        }

        var host = trimmed
        var portText: String?

        if trimmed.hasPrefix("[") //IPv6 goes in brackets because it has colons itself
        {
            guard let close = trimmed.firstIndex(of: "]") else
            {
                return nil
            }
            host = String(trimmed[trimmed.index(after: trimmed.startIndex) ..< close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.hasPrefix(":")
            {
                portText = String(rest.dropFirst())
            }
            else if !rest.isEmpty
            {
                return nil
            }
        }
        else if let colon = trimmed.lastIndex(of: ":")
        {
            if trimmed.filter({ $0 == ":" }).count > 1 //Bare IPv6 address
            {
                host = trimmed
            }
            else
            {
                host = String(trimmed[..<colon])
                portText = String(trimmed[trimmed.index(after: colon)...])
            }
        }

        guard !host.isEmpty else
        {
            return nil
        }

        var port = StrastProtocol.defaultPort
        if let portText
        {
            guard let value = UInt16(portText), value > 0 else
            {
                return nil
            }
            port = value
        }
        return (host, port)
    }

    public static func endpoint(host: String, port: UInt16) -> NWEndpoint
    {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)
    }
}
