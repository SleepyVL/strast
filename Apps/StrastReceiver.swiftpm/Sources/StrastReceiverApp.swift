#if os(iOS)
import StrastCore
import SwiftUI
import UIKit

//iPad receiver, finds the Mac with Bonjour and shows its screen fullscreen

@main
struct StrastReceiverApp: App
{
    var body: some Scene
    {
        WindowGroup
        {
            ReceiverScreen()
        }
    }
}

//Looks after the session and what the screen shows, on the main thread
@MainActor
final class ReceiverModel: ObservableObject
{
    @Published var statusText = ReceiverClient.State.searching.displayText
    @Published var showingPicture = false
    @Published var fillsScreen = false
    {
        didSet
        {
            videoView?.fillsScreen = fillsScreen
        }
    }

    private var videoView: VideoView?
    private var session: ReceiverSession?

    //Called once the VideoView exists
    func attach(_ view: VideoView)
    {
        guard videoView == nil else
        {
            return
        }
        videoView = view
        view.fillsScreen = fillsScreen

        let session = ReceiverSession(
            target: .discover(senderName: nil),
            deviceName: DeviceInfo.name,
            displaySize:
            { [weak view] in
                view?.nativeScreenSize ?? (0, 0)
            },
            layer: view.displayLayer
        )
        session.onStateChange =
        { [weak self] state in
            self?.statusText = state.displayText
        }
        session.onPictureChange =
        { [weak self] showing in
            self?.showingPicture = showing
            UIApplication.shared.isIdleTimerDisabled = showing //Keeps the screen awake while there's a picture
        }
        self.session = session
        session.start()
    }

    //iOS cuts the connection and the decoder in the background, so just stop and start again
    func becameActive()
    {
        session?.start()
    }

    func wentToBackground()
    {
        session?.stop()
        showingPicture = false
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

struct ReceiverScreen: View
{
    @StateObject private var model = ReceiverModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View
    {
        ZStack
        {
            Color.black
                .ignoresSafeArea()
            VideoSurface(model: model)
                .ignoresSafeArea()
            if !model.showingPicture
            {
                Text(model.statusText)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(40)
            }
        }
        .statusBarHidden(true) //Hides the status bar and home indicator
        .persistentSystemOverlays(.hidden)
        .onTapGesture(count: 2) //Double tap switches between fit and fill
        {
            model.fillsScreen.toggle()
        }
        .onChange(of: scenePhase)
        { _, phase in
            switch phase
            {
            case .active:
                model.becameActive()
            case .background:
                model.wentToBackground()
            default:
                break
            }
        }
    }
}

//Puts the UIKit VideoView into SwiftUI
struct VideoSurface: UIViewRepresentable
{
    let model: ReceiverModel

    func makeUIView(context: Context) -> VideoView
    {
        let view = VideoView(frame: .zero)
        model.attach(view)
        return view
    }

    func updateUIView(_ uiView: VideoView, context: Context)
    {
    }
}
#endif
