# Strast

Strast is an open source screen streaming app for macOS and iPadOS. It lets a Mac extend its screen to multiple devices at once, over WiFi, wired networking, or whatever transport makes sense, without relying on Apple's built in AirPlay or Sidecar.

## Why

AirPlay screen mirroring between Macs is capped to a fixed set of 16:9 and 4:3 resolutions, which means it never matches a real Mac display's actual aspect ratio and always leaves black bars. On top of that, Sidecar (Mac to iPad) and AirPlay to Mac share the same underlying system and can't run at the same time, so extending to more than one secondary screen at once isn't possible with Apple's own tools.

Strast is a custom app built to get around both of those limits at once.

## Status

**v1, mirror only.** The sending Mac captures its screen at full native resolution, compresses it to H.264 in hardware and streams it over the local network to any number of receivers at once. Each receiver shows it fullscreen, scaled to its own screen.

What's done:

- `strast-send`, the sender, for macOS: ScreenCaptureKit capture, VideoToolbox low latency H.264, Bonjour advertising, one stream fanned out to many receivers, and per receiver backpressure so a slow receiver never holds the others back
- `strast-receive`, the Mac receiver: fullscreen window, finds the sender by itself with Bonjour, reconnects if the sender goes away
- The iPad receiver app, sharing all its streaming code with the Mac receiver
- Unit tests and an end to end test that runs the whole pipeline on one Mac

What's been tested and what hasn't:

- Tested automatically on a MacBook Pro: the wire protocol, the hardware encoder and decoder, backpressure, and a full sender to two receivers run over loopback, using a moving test pattern instead of the real screen
- Not tested yet: capturing the real screen (it needs Screen Recording permission, which only you can grant), the on screen receiver window, real WiFi between two machines, and the iPad app on a real iPad (it builds for iPadOS with Xcode 27.3, but hasn't been installed and run on one yet)

Still planned after v1: wired transport (USB-C or Thunderbolt as a plain network link, same protocol), true independent extended displays per device, and input passthrough.

## How it works

```
MacBook Pro (strast-send)
  ScreenCaptureKit  ->  VideoToolbox H.264 encoder  ->  TCP server (Network.framework)
                                                             |
                                    one stream, fanned out over the local network
                                                             |
                                          +------------------+------------------+
                                          |                                     |
                              MacBook Air (strast-receive)            iPad (Strast Receiver)
                              TCP client -> AVSampleBufferDisplayLayer, fullscreen
```

1. **Capture.** ScreenCaptureKit hands over a new frame whenever something on screen changes, up to 60 a second, at the display's real pixel size (its size in points times its Retina scale). Frames arrive in the "420v" pixel format, the one the hardware encoder takes directly. If the display's resolution is changed while streaming (say to More Space), the capture follows it, and the receivers get the new size and a fresh keyframe.
2. **Encode.** VideoToolbox compresses each frame with Apple's low latency mode: no frame reordering, a steady bitrate (30 Mbit/s by default) and a keyframe every 2 seconds. A keyframe is a complete picture. Every other frame only stores what changed, which is why they're small, and why a receiver that misses one needs a fresh keyframe to recover.
3. **Send.** The sender listens on TCP and advertises itself over Bonjour as `_strast._tcp`. Each frame is encoded once and the same bytes go to every receiver. When a receiver joins, it gets the stream's config (picture size plus the SPS and PPS, the decoder's instruction sheet) and a keyframe straight away.
4. **Backpressure.** Receivers confirm how many bytes they've read. If one falls more than 250 ms behind (or is about to, judging by how fast it's reading), the sender stops sending it ordinary frames and waits until it has caught up, then restarts it from the next keyframe. Old pictures are worthless on a mirror, so it's better to skip ahead than to fall further and further behind. The "about to" check only kicks in when the receiver is clearly reading more slowly than the sender is sending, and only on a measurement from the last second, so a big keyframe or a brief Wi-Fi hiccup on a healthy link doesn't count.
5. **Show.** The receiver wraps each frame in a CMSampleBuffer marked "display immediately" and hands it to an AVSampleBufferDisplayLayer, which decodes in hardware and scales to the screen.

The wire protocol is a plain TCP stream of messages, each one a 4 byte big endian length, a 1 byte type and the payload. The message types are hello, config, frame, requestKeyframe and acknowledge. A requestKeyframe says how far the receiver had read, so the sender can ignore one that crossed a keyframe already on its way. The protocol is versioned in the hello. All of it is described at the top of `Sources/StrastCore/Protocol/StrastProtocol.swift`.

## Requirements

- macOS 14 or later on both Macs (developed on macOS 27, Apple silicon)
- The Xcode Command Line Tools (Swift 6.1 or later) for everything on the Mac side. Full Xcode isn't needed until the iPad app.
- For the iPad app: Xcode, and an iPad on iPadOS 17 or later

## Building and testing

```
swift build                     # debug build of everything
swift build -c release          # optimised build, use this for real streaming
swift test                      # unit tests
scripts/e2e-test.sh             # whole pipeline on this Mac: a sender and two receivers over 127.0.0.1
scripts/e2e-test.sh --bonjour   # the same, but the receivers find the sender with Bonjour
scripts/e2e-test.sh --slow-receiver   # adds a receiver throttled to 8 Mbit/s, and checks backpressure works
scripts/check-ios.sh            # compile checks the iPad code without Xcode
```

The unit tests use Swift Testing (`import Testing`), which ships with the Command Line Tools. XCTest doesn't, so it isn't used.

The end to end test needs no permissions. The sender runs with `--test-pattern`, which sends moving test frames (with a square of random noise to push the bitrate up like a busy screen) instead of capturing the screen, and the receivers run with `--headless`, which decodes without a window and exits once enough frames have arrived.

`scripts/check-ios.sh` compiles the shared code and the iPad app against Mac Catalyst, the iPad flavour of UIKit that's built into the macOS SDK. It catches nearly every mistake, but it isn't a real iOS build.

## Running it

Build first with `swift build -c release`. The binaries end up in `.build/release/`.

### The sender

```
.build/release/strast-send
```

That captures the main display and starts advertising. Useful options (`--help` lists them all):

| Option | What it does |
| --- | --- |
| `--display N` | Capture another display. `--list-displays` shows the numbers. |
| `--fps N` | Frame rate cap, default 60 |
| `--bitrate MBPS` | Bitrate in megabits per second, default 30. Lower it for weak WiFi. |
| `--port N` | TCP port, default 47420 |
| `--name NAME` | The name receivers see, default the Mac's name |
| `--no-cursor` | Leave the pointer out of the picture |
| `--max-lag MS` | How far behind a receiver may fall before frames are dropped for it, default 250 |
| `--test-pattern` | Send test frames instead of the screen |

Every 5 seconds the sender prints how each receiver is doing: frames per second sent, bitrate, frames dropped and how far behind it is.

While it runs, the sender keeps the Mac and its display awake, since ScreenCaptureKit stops sending pictures once the display sleeps. Quit the sender to let the Mac sleep again.

### The Mac receiver

```
.build/release/strast-receive
```

It looks for a sender with Bonjour, connects, and goes fullscreen. Control-Command-F leaves or re-enters fullscreen, F switches between fitting the whole picture and filling the screen, and Command-Q quits. If the sender stops, the receiver waits and reconnects when it comes back.

| Option | What it does |
| --- | --- |
| `--host ADDRESS[:PORT]` | Connect straight to an address instead of using Bonjour |
| `--sender NAME` | With more than one sender, pick one by name |
| `--fill` | Start in fill mode |
| `--windowed` | Don't go fullscreen |
| `--screen N` | Which screen to go fullscreen on |

## Permissions

macOS asks for two permissions, and each one belongs to whichever app macOS thinks is running Strast:

- **Screen Recording** (sender only). The first run asks for it and then exits. Turn it on in System Settings, Privacy & Security, Screen & System Audio Recording, then run the sender again. macOS also re-confirms this permission now and then.
- **Local Network** (sender and receiver). macOS asks the first time Strast looks for or advertises on the network. Without it Bonjour finds nothing, and the receiver says on screen that it needs Local Network access.

If you run the binaries straight from Terminal, it's **Terminal** (or your terminal app) that needs the permissions, since macOS counts the program as part of it. That's the quickest way to get going.

To give Strast its own identity instead, build the app bundles:

```
scripts/build-apps.sh
scripts/run-app.sh sender            # any strast-send options can follow
scripts/run-app.sh receiver
```

This makes `build/Strast Sender.app` and `build/Strast Receiver.app`, with Info.plist entries for local network use and Bonjour, and signs them. `run-app.sh` launches them through `open`, so macOS treats them as their own apps, and shows their log in the terminal.

### Keeping permissions across rebuilds

macOS remembers permissions against an app's code signature. Without a certificate the apps are signed "ad hoc", which gives a different signature every build, so macOS asks again after each one. A free self-signed certificate fixes that:

1. Open Keychain Access, then from the menu bar choose Keychain Access, Certificate Assistant, Create a Certificate.
2. Name it `Strast Local Signing`, set Identity Type to Self Signed Root and Certificate Type to Code Signing, and create it.
3. Run `scripts/build-apps.sh` again. It finds the certificate by name and signs with it. The first time, macOS may ask whether `codesign` can use the key: choose Always Allow.

To use a certificate with a different name, set `STRAST_SIGNING_IDENTITY` to its name when running the script.

## The iPad app

The iPad receiver lives in `Apps/StrastReceiver.swiftpm`. It's an "app package", a Swift package that Xcode opens and runs as an app with no project file, and it uses the same StrastCore code as the Mac receiver. It can't be built with the Command Line Tools alone, so this part needs Xcode set up first. Swift Playgrounds can't build it either, because it reaches the shared code through a local path and Playgrounds only adds packages by URL.

0. Open Xcode once, accept the licence and let it install its components, plus the iOS platform if it offers it. (On a Mac without Xcode, install it from the App Store first.)
1. Open `Apps/StrastReceiver.swiftpm` in Xcode. Keep the repo in a folder called `strast`, because the app finds the shared code at `../..` by that name.
2. Plug the iPad in with a cable. On the iPad, turn on Settings, Privacy & Security, Developer Mode, and restart it when asked.
3. In Xcode, pick the iPad as the run destination. Under the app's Signing & Capabilities, choose your team (a free personal team with your Apple ID works).
4. Press Run. The first time, the iPad may refuse to open the app until you trust your developer certificate in Settings, General, VPN & Device Management.
5. When the app asks to find devices on your local network, allow it. If it was refused, the app says so; turn it on in Settings, Privacy & Security, Local Network.

It then finds the Mac's sender on its own and shows the picture fullscreen. Double tap switches between fit and fill. With a free Apple ID the app stops opening after 7 days and needs running from Xcode again. A paid developer account removes that limit.

## Known limits

- **Mirror only.** Every receiver gets the same picture. Separate extended displays need a virtual display API, planned for later.
- **One stream size.** The stream is the sender's own resolution and each receiver scales it to fit. Between the MacBook Pro and MacBook Air the shapes are almost the same, so the bars are tiny. The iPad's screen is squarer (4:3), so in fit mode it gets bars at the top and bottom, and fill mode crops the sides instead.
- **H.264 only.** Fine for built in Mac displays, but H.264 tops out around 4096 pixels wide, so a 5K or 6K external display won't encode. HEVC would fix that, and the protocol already has a codec field for it.
- **Slow links get a choppy picture.** All receivers share one encoder, so a receiver on a link slower than the bitrate can't be given a lighter stream. Backpressure keeps it close to live (a few hundred milliseconds behind) by skipping frames, but it may only see a few frames a second. Lowering `--bitrate` helps everyone on weak WiFi.
- **No security yet.** Anyone on the same network can connect and watch. Only run it on networks you trust.
- **No audio.**
- **The iPad app finds the Mac only by Bonjour.** There's no box for typing an address yet.
- **Latency figures are from the loopback test.** On one Mac, capture to decoded picture averages about 9 ms. Over WiFi, add the network's own delay on top.

## Project layout

```
Package.swift                 the Swift package: StrastCore, strast-send, strast-receive, tests
Sources/StrastCore/           shared code
    Protocol/                 message types and the byte format
    Video/                    H.264 encoder, decoder, sample buffer building, test pattern
    Network/                  TCP settings, backpressure
    Receiver/                 discovery, connection, display layer, VideoView
Sources/strast-send/          the sender
Sources/strast-receive/       the Mac receiver
Tests/StrastCoreTests/        unit tests
Apps/StrastReceiver.swiftpm/  the iPad app
scripts/                      end to end test, iPad compile check, app bundles and signing
```

## Licence

Not finalised yet. Leaning towards MIT.
