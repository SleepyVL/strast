import AppKit
import StrastCore

//On screen Mac receiver, one fullscreen window with a VideoView in it
final class WindowReceiver: NSObject, NSApplicationDelegate, NSWindowDelegate
{
    private let options: ReceiverOptions
    private var window: NSWindow!
    private var videoView: VideoView!
    private var statusLabel: NSTextField!
    private var session: ReceiverSession!
    private var activity: NSObjectProtocol?
    private var cursorTimer: Timer?

    init(options: ReceiverOptions)
    {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification)
    {
        buildMenu()

        let screens = NSScreen.screens
        var screen = NSScreen.main ?? screens[0]
        if let number = options.screenNumber, number <= screens.count
        {
            screen = screens[number - 1]
        }

        window = NSWindow(contentRect: screen.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false, screen: screen)
        window.title = "Strast"
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self

        //Holds the video with the status text on top
        let container = NSView(frame: window.contentLayoutRect)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor

        videoView = VideoView(frame: container.bounds)
        videoView.autoresizingMask = [.width, .height]
        videoView.fillsScreen = options.fill
        container.addSubview(videoView)

        statusLabel = NSTextField(wrappingLabelWithString: "")
        statusLabel.alignment = .center
        statusLabel.textColor = NSColor(white: 0.85, alpha: 1)
        statusLabel.font = NSFont.systemFont(ofSize: 22, weight: .medium)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, multiplier: 0.8),
        ])

        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !options.windowed
        {
            window.toggleFullScreen(nil)
        }

        //Stops the display sleeping, nobody touches the keyboard so macOS would dim it
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Showing a Strast stream")

        //Real pixel size of the screen, sent to the sender in hello
        let scale = screen.backingScaleFactor
        let pixelSize = (width: Int(screen.frame.width * scale), height: Int(screen.frame.height * scale))

        session = ReceiverSession(target: options.target, deviceName: options.deviceName, displaySize: { pixelSize }, layer: videoView.displayLayer)
        session.onStateChange =
        { [weak self] state in
            self?.statusLabel.stringValue = state.displayText
        }
        session.onPictureChange =
        { [weak self] showing in
            self?.statusLabel.isHidden = showing
        }
        statusLabel.stringValue = ReceiverClient.State.searching.displayText
        session.start()

        //Hides the pointer a few seconds after it stops moving
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true)
        { _ in
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool
    {
        true
    }

    func applicationWillTerminate(_ notification: Notification)
    {
        session?.stop()
        if let activity
        {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    @objc private func toggleFill(_ sender: Any?)
    {
        videoView.fillsScreen.toggle()
    }

    //Small menu bar so Command-Q and the fullscreen shortcut work
    private func buildMenu()
    {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Strast Receiver", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let fullScreen = viewMenu.addItem(withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        let fill = viewMenu.addItem(withTitle: "Fit or Fill Screen", action: #selector(toggleFill(_:)), keyEquivalent: "f")
        fill.keyEquivalentModifierMask = []
        fill.target = self
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        NSApp.mainMenu = mainMenu
    }
}
