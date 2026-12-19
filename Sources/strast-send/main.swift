import AppKit
import CoreGraphics
import Foundation
import StrastCore

//strast-send captures this Mac's display, compresses it to H.264 and streams it to every receiver

setvbuf(stdout, nil, _IOLBF, 0) //Prints each log line straight away, even into a file or pipe

let options: SenderOptions
do
{
    options = try SenderOptions.parse(Array(CommandLine.arguments.dropFirst()))
}
catch
{
    print("strast-send: \(error)\n")
    print(SenderOptions.usage)
    exit(2)
}

if options.showHelp
{
    print(SenderOptions.usage)
    exit(0)
}

//ScreenCaptureKit needs a window server connection, which NSApplication sets up
//.prohibited keeps it out of the Dock since it's a command line tool
func startAppKit()
{
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
}

//macOS asks for Screen Recording once per app, tied to its code signature (see scripts/build-apps.sh)
func checkScreenRecordingPermission()
{
    if CGPreflightScreenCaptureAccess()
    {
        return
    }
    print("""
    strast-send needs Screen Recording permission to capture the screen.

    macOS should now show a prompt or add this app to the list in
    System Settings, Privacy & Security, Screen & System Audio Recording.
    Turn it on there, then run strast-send again.

    If you run strast-send from Terminal, it's Terminal (or your terminal app)
    that needs the permission. If you use the app bundle from
    scripts/build-apps.sh, it's "Strast Sender".
    """)
    CGRequestScreenCaptureAccess()
    exit(1)
}

if options.listDisplays
{
    startAppKit()
    checkScreenRecordingPermission()
    Task
    {
        do
        {
            print("Displays:")
            try await ScreenCaptureFeeder.listDisplays()
            exit(0)
        }
        catch
        {
            print("Couldn't list displays: \(error.localizedDescription)")
            exit(1)
        }
    }
    NSApp.run()
}

//One serial queue for everything, capture, encoder output, networking and timers
let queue = DispatchQueue(label: "strast.sender", qos: .userInteractive)

let server = StreamServer(
    settings: StreamServer.Settings(
        port: options.port,
        advertise: options.advertise,
        serviceName: options.serviceName,
        maximumLagMicros: options.maximumLagMicros
    ),
    queue: queue
)
server.onFatalError =
{ message in
    Log.info(message)
    exit(1)
}

let pipeline = SenderPipeline(
    settings: SenderPipeline.Settings(
        frameRate: options.frameRate,
        bitrate: options.bitrate,
        keyframeInterval: options.keyframeInterval,
        preferLowLatency: options.preferLowLatency
    ),
    server: server,
    queue: queue
)

var testPattern: TestPatternFeeder?
var screenCapture: ScreenCaptureFeeder?
var streamingActivity: NSObjectProtocol? //Tells macOS the user is waiting on this, see below

func shutDown()
{
    queue.sync
    {
        testPattern?.stop()
        screenCapture?.stop()
        pipeline.stop()
        server.stop()
    }
    //Not strictly needed, macOS drops it when the process ends anyway
    if let streamingActivity
    {
        ProcessInfo.processInfo.endActivity(streamingActivity)
    }
    Log.info("Stopped")
    exit(0)
}

//Ctrl-C and kill shut down cleanly so receivers notice straight away instead of timing out
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interruptSource.setEventHandler(handler: shutDown)
interruptSource.resume()
let terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminateSource.setEventHandler(handler: shutDown)
terminateSource.resume()

Log.info("Strast sender, protocol \(StrastProtocol.version)")
do
{
    try queue.sync
    {
        try server.start()
        pipeline.start()
    }
}
catch
{
    Log.info("Couldn't start listening: \(error)")
    exit(1)
}

//Keeps the display and Mac awake and App Nap off while streaming, otherwise capture stops and receivers freeze
//.latencyCritical keeps the timers precise
streamingActivity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
    reason: "Streaming the screen to Strast receivers"
)

if options.testPattern
{
    let feeder = TestPatternFeeder(pipeline: pipeline, width: options.testPatternWidth, height: options.testPatternHeight, frameRate: options.frameRate)
    queue.sync
    {
        server.setDisplaySize(width: feeder.size.width, height: feeder.size.height)
        feeder.start()
    }
    testPattern = feeder
    Log.info("Sending a \(feeder.size.width)x\(feeder.size.height) test pattern")
    dispatchMain()
}
else
{
    startAppKit()
    checkScreenRecordingPermission()
    let feeder = ScreenCaptureFeeder(pipeline: pipeline, displayNumber: options.displayNumber, frameRate: options.frameRate, showCursor: options.showCursor)
    screenCapture = feeder
    Task
    {
        do
        {
            try await feeder.start()
            let size = feeder.captureSize
            queue.async
            {
                server.setDisplaySize(width: size.width, height: size.height)
            }
        }
        catch
        {
            Log.info("Couldn't start screen capture: \(error)")
            exit(1)
        }
    }
    NSApp.run()
}
