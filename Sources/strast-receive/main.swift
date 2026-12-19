import AppKit
import Foundation
import StrastCore

//Mac receiver, finds a sender and shows its screen fullscreen
//--headless decodes with no window, which is what the tests use

setvbuf(stdout, nil, _IOLBF, 0)

let options: ReceiverOptions
do
{
    options = try ReceiverOptions.parse(Array(CommandLine.arguments.dropFirst()))
}
catch
{
    print("strast-receive: \(error)\n")
    print(ReceiverOptions.usage)
    exit(2)
}

if options.showHelp
{
    print(ReceiverOptions.usage)
    exit(0)
}

Log.info("Strast receiver, protocol \(StrastProtocol.version)")

if options.headless
{
    let receiver = HeadlessReceiver(options: options)
    receiver.start()
    dispatchMain()
}
else
{
    let app = NSApplication.shared
    app.setActivationPolicy(.regular) //Gives a Dock icon and lets the window come to the front without an app bundle
    let delegate = WindowReceiver(options: options)
    app.delegate = delegate
    app.run()
}
