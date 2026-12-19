import CoreMedia
import Foundation
import Network

//Network side of the receiver, used by the Mac app, the headless receiver and the iPad app
//Finds a sender, connects, reads the messages and hands frames on. Retries if the connection drops
public final class ReceiverClient
{
    public enum Target: Equatable, Sendable
    {
        case discover(senderName: String?) //Find a sender with Bonjour, nil takes the first one found
        case host(String, UInt16) //Connect straight to an address
    }

    public enum State: Equatable, Sendable
    {
        case idle
        case searching
        case connecting(String)
        case streaming(String)
        case retrying(String)
    }

    public let target: Target
    public let queue: DispatchQueue

    //Callbacks, all called on queue
    public var onStateChange: ((State) -> Void)?
    public var onFormat: ((StreamConfig, CMVideoFormatDescription) -> Void)?
    public var onSample: ((CMSampleBuffer, FrameMessage) -> Void)?

    public private(set) var state: State = .idle

    public var readLimitBytesPerSecond = 0 //Testing only, pretends to be on slow Wi-Fi. 0 means no limit

    private let deviceName: String
    private let displaySize: () -> (width: Int, height: Int)
    private var running = false
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var decoder = MessageDecoder()
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private var lastKeyframeRequestMicros: Int64 = 0
    private var lastAcknowledged: UInt64 = 0
    private var senderName = ""
    //Old connections can still send callbacks after a new one starts
    //so each callback checks this number and ignores itself if it is old
    private var attempt = 0

    //displaySize is a function because the iPad screen size isn't known until the view is on screen
    public init(target: Target, deviceName: String, displaySize: @escaping () -> (width: Int, height: Int), queue: DispatchQueue = DispatchQueue(label: "strast.receiver", qos: .userInteractive))
    {
        self.target = target
        self.deviceName = deviceName
        self.displaySize = displaySize
        self.queue = queue
    }

    public func start()
    {
        queue.async
        {
            guard !self.running else
            {
                return
            }
            self.running = true
            self.begin()
        }
    }

    public func stop()
    {
        queue.async
        {
            self.running = false
            self.tearDown()
            self.setState(.idle)
        }
    }

    //Asks the sender for a keyframe, rate limited so it is safe to call often
    public func requestKeyframe()
    {
        queue.async
        {
            self.sendKeyframeRequest()
        }
    }

    private func begin()
    {
        guard running else
        {
            return
        }
        switch target
        {
        case .discover(let name):
            startBrowsing(for: name)
        case .host(let host, let port):
            connect(to: StrastNetwork.endpoint(host: host, port: port), label: "\(host):\(port)")
        }
    }

    private func tearDown()
    {
        attempt += 1
        browser?.cancel()
        browser = nil
        connection?.cancel()
        connection = nil
        format = nil
    }

    private func setState(_ newState: State)
    {
        guard newState != state else
        {
            return
        }
        state = newState
        onStateChange?(newState)
    }

    //Drops everything and tries again after a short wait
    private func fail(_ reason: String, attempt failedAttempt: Int, retryAfter delay: Double = 1)
    {
        guard failedAttempt == attempt, running else
        {
            return
        }
        Log.info(reason)
        tearDown()
        setState(.retrying(reason))
        let retryAttempt = attempt
        queue.asyncAfter(deadline: .now() + delay)
        {
            guard retryAttempt == self.attempt else
            {
                return
            }
            self.begin()
        }
    }

    private func startBrowsing(for name: String?)
    {
        attempt += 1
        let browseAttempt = attempt
        setState(.searching)

        //Bonjour lets devices on the network announce themselves, so no typed address is needed
        let browser = NWBrowser(for: .bonjour(type: StrastProtocol.serviceType, domain: nil), using: StrastNetwork.tcpParameters())
        browser.browseResultsChangedHandler =
        { [weak self] results, _ in
            self?.handleBrowseResults(results, wanted: name, attempt: browseAttempt)
        }
        browser.stateUpdateHandler =
        { [weak self] state in
            guard let self else
            {
                return
            }
            switch state
            {
            case .failed(let error):
                self.fail("Bonjour browsing failed: \(error)", attempt: browseAttempt, retryAfter: 2)
            case .waiting(let error):
                //Usually waiting for the user to allow Local Network access
                Log.info("Bonjour browsing is waiting: \(error). If this persists, check Local Network permission in Privacy & Security.")
                //PolicyDenied means Local Network access is off, show it on screen as nobody sees the log on an iPad
                if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied), browseAttempt == self.attempt
                {
                    self.setState(.retrying(Self.localNetworkAdvice))
                }
            case .ready:
                //Access was allowed, so take the advice off the screen
                if browseAttempt == self.attempt, case .retrying = self.state
                {
                    self.setState(.searching)
                }
            default:
                break
            }
        }
        self.browser = browser
        browser.start(queue: queue)
        if let name
        {
            Log.info("Looking for a Strast sender called \"\(name)\"")
        }
        else
        {
            Log.info("Looking for a Strast sender on the network")
        }
    }

    //Where to turn Local Network access on for each system
    #if os(macOS)
    private static let localNetworkAdvice = "Strast needs Local Network access. Turn it on in System Settings, Privacy & Security, Local Network."
    #else
    private static let localNetworkAdvice = "Strast needs Local Network access. Turn it on in Settings, Privacy & Security, Local Network."
    #endif

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>, wanted: String?, attempt browseAttempt: Int)
    {
        guard browseAttempt == attempt, browser != nil else
        {
            return
        }

        //Picks the wanted sender, or the first alphabetically so it picks the same one each time
        var candidates: [(name: String, endpoint: NWEndpoint)] = []
        for result in results
        {
            if case .service(let name, _, _, _) = result.endpoint
            {
                if let wanted, name.caseInsensitiveCompare(wanted) != .orderedSame
                {
                    continue
                }
                candidates.append((name, result.endpoint))
            }
        }
        guard let chosen = candidates.sorted(by: { $0.name < $1.name }).first else
        {
            return
        }

        Log.info("Found sender \"\(chosen.name)\"")
        browser?.cancel()
        browser = nil
        connect(to: chosen.endpoint, label: chosen.name)
    }

    private func connect(to endpoint: NWEndpoint, label: String)
    {
        attempt += 1
        let connectionAttempt = attempt
        decoder = MessageDecoder()
        lastAcknowledged = 0
        format = nil
        waitingForKeyframe = true
        senderName = label
        setState(.connecting(label))

        let connection = NWConnection(to: endpoint, using: StrastNetwork.tcpParameters())
        connection.stateUpdateHandler =
        { [weak self] state in
            guard let self, connectionAttempt == self.attempt else
            {
                return
            }
            switch state
            {
            case .ready:
                Log.info("Connected to \(label)")
                let size = self.displaySize()
                self.send(.hello(Hello(role: .receiver, deviceName: self.deviceName, displayWidth: size.width, displayHeight: size.height)))
                self.receiveNext(attempt: connectionAttempt)
            case .waiting(let error):
                //Couldn't connect, so use our own retry as it redoes the Bonjour lookup in case the sender moved port
                self.fail("Couldn't reach \(label): \(error)", attempt: connectionAttempt)
            case .failed(let error):
                self.fail("Connection to \(label) failed: \(error)", attempt: connectionAttempt)
            default:
                break
            }
        }
        self.connection = connection
        connection.start(queue: queue)
    }

    private func receiveNext(attempt connectionAttempt: Int)
    {
        let maximum = readLimitBytesPerSecond > 0 ? 16 * 1024 : 1 << 20
        connection?.receive(minimumIncompleteLength: 1, maximumLength: maximum)
        { [weak self] content, _, isComplete, error in
            guard let self, connectionAttempt == self.attempt else
            {
                return
            }
            if let content, !content.isEmpty
            {
                self.handleIncoming(content, attempt: connectionAttempt)
                guard connectionAttempt == self.attempt else
                {
                    return
                }
            }
            if let error
            {
                self.fail("Lost the connection to \(self.senderName): \(error)", attempt: connectionAttempt)
                return
            }
            if isComplete
            {
                self.fail("\(self.senderName) closed the connection", attempt: connectionAttempt)
                return
            }
            if self.readLimitBytesPerSecond > 0, let content
            {
                //Waits as long as these bytes would take at the limited rate
                let delay = Double(content.count) / Double(self.readLimitBytesPerSecond)
                self.queue.asyncAfter(deadline: .now() + delay)
                {
                    if connectionAttempt == self.attempt
                    {
                        self.receiveNext(attempt: connectionAttempt)
                    }
                }
                return
            }
            self.receiveNext(attempt: connectionAttempt)
        }
    }

    private func handleIncoming(_ chunk: Data, attempt connectionAttempt: Int)
    {
        decoder.append(chunk)
        do
        {
            while let message = try decoder.next()
            {
                handle(message, attempt: connectionAttempt)
                if connectionAttempt != attempt
                {
                    return
                }
            }
        }
        catch
        {
            fail("The stream from \(senderName) was corrupt (\(error))", attempt: connectionAttempt)
            return
        }

        //Tells the sender how far we've got, see ClientPacer for why
        if decoder.bytesConsumed != lastAcknowledged
        {
            lastAcknowledged = decoder.bytesConsumed
            send(.acknowledge(bytesReceived: lastAcknowledged))
        }
    }

    private func handle(_ message: Message, attempt connectionAttempt: Int)
    {
        switch message
        {
        case .hello(let hello):
            guard hello.version == StrastProtocol.version else
            {
                fail("\(hello.deviceName) speaks Strast protocol \(hello.version), this receiver speaks \(StrastProtocol.version). Update both to the same version.", attempt: connectionAttempt, retryAfter: 5)
                return
            }
            senderName = hello.deviceName
            Log.info("Sender is \(hello.deviceName), screen \(hello.displayWidth)x\(hello.displayHeight)")
            setState(.streaming(hello.deviceName))

        case .config(let config):
            do
            {
                let newFormat = try SampleBufferBuilder.formatDescription(for: config)
                format = newFormat
                waitingForKeyframe = true //A new config can mean a new size, so start clean from a keyframe
                Log.info("Stream is \(config.width)x\(config.height) H.264")
                onFormat?(config, newFormat)
            }
            catch
            {
                fail("Couldn't use the stream config: \(error)", attempt: connectionAttempt)
            }

        case .frame(let frame):
            guard let format else
            {
                sendKeyframeRequest()
                return
            }
            if waitingForKeyframe
            {
                guard frame.isKeyframe else
                {
                    sendKeyframeRequest()
                    return
                }
                waitingForKeyframe = false
            }
            do
            {
                let sample = try SampleBufferBuilder.sampleBuffer(for: frame, format: format)
                onSample?(sample, frame)
            }
            catch
            {
                Log.info("Skipped a frame: \(error)")
                waitingForKeyframe = true
                sendKeyframeRequest()
            }

        case .requestKeyframe, .acknowledge, .unknown:
            break //Not meant for receivers or from a newer version
        }
    }

    private func sendKeyframeRequest()
    {
        let now = HostClock.nowMicros()
        guard connection != nil, now - lastKeyframeRequestMicros > 250_000 else
        {
            return
        }
        lastKeyframeRequestMicros = now
        //Sends how far we've read so the sender can ignore it if a keyframe is already on its way
        send(.requestKeyframe(consumedBytes: decoder.bytesConsumed))
    }

    private func send(_ message: Message)
    {
        connection?.send(content: message.encoded(), completion: .contentProcessed
        { error in
            if let error
            {
                Log.info("Sending to the sender failed: \(error)")
            }
        })
    }
}
