import AVFoundation

//A view that is just the display layer, same name on Mac and iPad so the receiver code matches

#if os(macOS)
import AppKit

public final class VideoView: NSView
{
    public let displayLayer = AVSampleBufferDisplayLayer()

    public override init(frame frameRect: NSRect)
    {
        super.init(frame: frameRect)
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        wantsLayer = true //Makes AppKit call makeBackingLayer, so our layer is kept the size of the view
    }

    required init?(coder: NSCoder)
    {
        fatalError("VideoView is only made in code")
    }

    public override func makeBackingLayer() -> CALayer
    {
        displayLayer
    }

    //Fit shows the whole picture with bars, fill covers the screen and crops the edges
    public var fillsScreen: Bool
    {
        get
        {
            displayLayer.videoGravity == .resizeAspectFill
        }
        set
        {
            displayLayer.videoGravity = newValue ? .resizeAspectFill : .resizeAspect
        }
    }
}

#elseif os(iOS)
import UIKit

public final class VideoView: UIView
{
    //UIKit makes the view's layer from this class, so the layer is the display layer
    public override class var layerClass: AnyClass
    {
        AVSampleBufferDisplayLayer.self
    }

    public var displayLayer: AVSampleBufferDisplayLayer
    {
        layer as! AVSampleBufferDisplayLayer
    }

    public override init(frame: CGRect)
    {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder)
    {
        fatalError("VideoView is only made in code")
    }

    public var fillsScreen: Bool
    {
        get
        {
            displayLayer.videoGravity == .resizeAspectFill
        }
        set
        {
            displayLayer.videoGravity = newValue ? .resizeAspectFill : .resizeAspect
        }
    }

    //Real pixel size of the screen, locked because the network queue reads it off the main thread
    private let sizeLock = NSLock()
    private var cachedScreenSize = (width: 0, height: 0)

    public var nativeScreenSize: (width: Int, height: Int)
    {
        sizeLock.lock()
        defer
        {
            sizeLock.unlock()
        }
        return cachedScreenSize
    }

    public override func didMoveToWindow()
    {
        super.didMoveToWindow()
        guard let screen = window?.windowScene?.screen else
        {
            return
        }
        let bounds = screen.nativeBounds //Always portrait, whichever way the iPad is held
        sizeLock.lock()
        cachedScreenSize = (Int(bounds.width), Int(bounds.height))
        sizeLock.unlock()
    }
}
#endif
