import Foundation
import Network
import StrastCore

//One connected receiver, from the sender's side
final class ClientSession
{
    let id: Int
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let senderHello: () -> Hello
    //Receivers only send tiny messages, so a low limit stops a bad peer making us buffer 32 MB
    private var decoder = MessageDecoder(maximumPayloadSize: StrastProtocol.maximumReceiverPayloadSize)
    private var closed = false

    private(set) var pacer: ClientPacer
    private(set) var hello: Hello?
    //Last config sent, so a new one goes out if the stream changes size
    var lastConfigSent: StreamConfig?

    //Counters for the stats line
    var framesSentSinceReport = 0
    var bytesSentSinceReport = 0
    var droppedAtLastReport: UInt64 = 0

    //Callbacks, all on queue
    var onReady: ((ClientSession) -> Void)?
    var onKeyframeWanted: ((ClientSession) -> Void)?
    var onClosed: ((ClientSession, String) -> Void)?

    init(id: Int, connection: NWConnection, queue: DispatchQueue, maximumLagMicros: Int64, senderHello: @escaping () -> Hello)
    {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.senderHello = senderHello
        self.pacer = ClientPacer(maximumLagMicros: maximumLagMicros)
    }

    var isReady: Bool
    {
        hello != nil && !closed
    }

    var name: String
    {
        if let hello
        {
            return hello.deviceName
        }
        return "receiver \(id) (\(connection.endpoint))"
    }

    func start()
    {
        connection.stateUpdateHandler =
        { [weak self] state in
            guard let self else
            {
                return
            }
            switch state
            {
            case .ready:
                self.send(Message.hello(self.senderHello()).encoded())
                self.receiveNext()
            case .failed(let error):
                self.close("connection failed: \(error)")
            case .waiting(let error):
                self.close("connection stalled: \(error)")
            default:
                break
            }
        }
        connection.start(queue: queue)

        //Closes anything that doesn't say hello within 5 seconds, it isn't a Strast receiver
        queue.asyncAfter(deadline: .now() + 5)
        { [weak self] in
            if let self, self.hello == nil
            {
                self.close("no hello within 5 seconds")
            }
        }
    }

    func close(_ reason: String)
    {
        guard !closed else
        {
            return
        }
        closed = true
        connection.cancel()
        onClosed?(self, reason)
    }

    //Sends bytes that are already a whole encoded message
    func send(_ bytes: Data)
    {
        guard !closed else
        {
            return
        }
        pacer.recordSent(bytes.count, nowMicros: HostClock.nowMicros())
        connection.send(content: bytes, completion: .contentProcessed
        { [weak self] error in
            if let error
            {
                self?.close("send failed: \(error)")
            }
        })
    }

    //Offers a frame, the pacer decides if it actually gets sent
    func offerFrame(_ bytes: Data, isKeyframe: Bool)
    {
        guard pacer.decide(isKeyframe: isKeyframe, nowMicros: HostClock.nowMicros()) == .send else
        {
            return
        }
        send(bytes)
        framesSentSinceReport += 1
        bytesSentSinceReport += bytes.count
    }

    func requireKeyframe()
    {
        pacer.requireKeyframe()
    }

    private func receiveNext()
    {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024)
        { [weak self] content, _, isComplete, error in
            guard let self, !self.closed else
            {
                return
            }
            if let content, !content.isEmpty
            {
                self.decoder.append(content)
                do
                {
                    while let message = try self.decoder.next()
                    {
                        self.handle(message)
                    }
                }
                catch
                {
                    self.close("sent something that isn't Strast (\(error))")
                    return
                }
            }
            if let error
            {
                self.close("connection lost: \(error)")
                return
            }
            if isComplete
            {
                self.close("disconnected")
                return
            }
            self.receiveNext()
        }
    }

    private func handle(_ message: Message)
    {
        switch message
        {
        case .hello(let hello):
            guard hello.version == StrastProtocol.version else
            {
                close("speaks protocol \(hello.version), this sender speaks \(StrastProtocol.version)")
                return
            }
            guard hello.role == .receiver else
            {
                close("said hello as a sender, not a receiver")
                return
            }
            guard self.hello == nil else
            {
                return
            }
            self.hello = hello
            onReady?(self)

        case .requestKeyframe(let consumedBytes):
            //Its decoder lost track so get a new keyframe made, unless one is already on its way
            if pacer.receiverRequestedKeyframe(consumedBytes: consumedBytes)
            {
                onKeyframeWanted?(self)
            }

        case .acknowledge(let total):
            let now = HostClock.nowMicros()
            pacer.recordAcknowledged(total: total, nowMicros: now)
            if pacer.wantsKeyframe(nowMicros: now)
            {
                onKeyframeWanted?(self)
            }

        case .config, .frame, .unknown:
            break
        }
    }
}

//Listens for receivers, advertises over Bonjour and sends every frame to every receiver
final class StreamServer
{
    struct Settings
    {
        var port: UInt16
        var advertise: Bool
        var serviceName: String
        var maximumLagMicros: Int64
    }

    private let settings: Settings
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var sessions: [Int: ClientSession] = [:]
    private var nextID = 1
    private var sequence: UInt32 = 0
    private var displayWidth = 0
    private var displayHeight = 0

    //Called when a receiver needs a keyframe (just joined, decoder broke or caught up after drops)
    var onKeyframeNeeded: (() -> Void)?
    var onFatalError: ((String) -> Void)?

    init(settings: Settings, queue: DispatchQueue)
    {
        self.settings = settings
        self.queue = queue
    }

    var readyClientCount: Int
    {
        sessions.values.filter(\.isReady).count
    }

    func setDisplaySize(width: Int, height: Int)
    {
        displayWidth = width
        displayHeight = height
    }

    func start() throws
    {
        let parameters = StrastNetwork.tcpParameters()
        parameters.allowLocalEndpointReuse = true //Lets the sender restart on the same port straight away

        let port = settings.port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: settings.port)!
        let listener = try NWListener(using: parameters, on: port)

        if settings.advertise
        {
            //Bonjour announcement, tells the network there's a _strast._tcp service on this port
            listener.service = NWListener.Service(name: settings.serviceName, type: StrastProtocol.serviceType)
            listener.serviceRegistrationUpdateHandler =
            { change in
                if case .add(let endpoint) = change, case .service(let name, _, _, _) = endpoint
                {
                    Log.info("Advertising on Bonjour as \"\(name)\"")
                }
            }
        }

        listener.stateUpdateHandler =
        { [weak self] state in
            switch state
            {
            case .ready:
                if let port = listener.port
                {
                    Log.info("Listening on TCP port \(port.rawValue)")
                }
            case .failed(let error):
                self?.onFatalError?("The network listener failed: \(error)")
            case .waiting(let error):
                Log.info("The network listener is waiting: \(error)")
            default:
                break
            }
        }
        listener.newConnectionHandler =
        { [weak self] connection in
            self?.accept(connection)
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    func stop()
    {
        listener?.cancel()
        listener = nil
        for session in sessions.values
        {
            session.close("sender stopping")
        }
        sessions.removeAll()
    }

    private func accept(_ connection: NWConnection)
    {
        let id = nextID
        nextID += 1
        let session = ClientSession(id: id, connection: connection, queue: queue, maximumLagMicros: settings.maximumLagMicros)
        { [weak self] in
            Hello(role: .sender, deviceName: self?.settings.serviceName ?? "Strast", displayWidth: self?.displayWidth ?? 0, displayHeight: self?.displayHeight ?? 0)
        }
        session.onReady =
        { [weak self] session in
            guard let self, let hello = session.hello else
            {
                return
            }
            Log.info("\(hello.deviceName) joined (screen \(hello.displayWidth)x\(hello.displayHeight)), \(self.readyClientCount) receiver(s) now")
            self.onKeyframeNeeded?() //It needs a keyframe before it can show anything
        }
        session.onKeyframeWanted =
        { [weak self] _ in
            self?.onKeyframeNeeded?()
        }
        session.onClosed =
        { [weak self] session, reason in
            guard let self else
            {
                return
            }
            self.sessions[session.id] = nil
            Log.info("\(session.name) left: \(reason). \(self.readyClientCount) receiver(s) now")
        }
        sessions[id] = session
        session.start()
    }

    //Sends one frame to every receiver that's ready for it
    func broadcast(_ frame: EncodedFrame)
    {
        let ready = sessions.values.filter(\.isReady)
        guard !ready.isEmpty else
        {
            return
        }

        sequence &+= 1
        //Encodes once and shares the bytes, Data is copy-on-write so every send uses the same memory
        let bytes = Message.frame(FrameMessage(sequence: sequence, isKeyframe: frame.isKeyframe, presentationTimeMicros: frame.presentationTimeMicros, data: frame.data)).encoded()
        let config = frame.config

        var someoneWantsKeyframe = false
        let now = HostClock.nowMicros()
        for session in ready
        {
            if session.lastConfigSent != config
            {
                //First frame for this receiver or the stream changed size
                //so send the config (it's tiny) and it needs a keyframe to start from
                session.send(Message.config(config).encoded())
                session.lastConfigSent = config
                session.requireKeyframe()
            }
            session.offerFrame(bytes, isKeyframe: frame.isKeyframe)
            if session.pacer.wantsKeyframe(nowMicros: now)
            {
                someoneWantsKeyframe = true
            }
        }
        if someoneWantsKeyframe
        {
            onKeyframeNeeded?()
        }
    }

    //One line per receiver for the stats
    func statsLines(interval: Double) -> [String]
    {
        sessions.values.filter(\.isReady).sorted { $0.id < $1.id }.map
        { session in
            let fps = Double(session.framesSentSinceReport) / interval
            let rate = Double(session.bytesSentSinceReport) / interval
            let dropped = session.pacer.framesDropped - session.droppedAtLastReport
            session.framesSentSinceReport = 0
            session.bytesSentSinceReport = 0
            session.droppedAtLastReport = session.pacer.framesDropped
            let lag = Double(session.pacer.lagMicros(nowMicros: HostClock.nowMicros())) / 1000
            return String(format: "  %@: %.1f fps, %@, %llu dropped, %.0f ms behind", session.name, fps, Format.megabits(perSecond: rate), dropped, lag)
        }
    }
}
