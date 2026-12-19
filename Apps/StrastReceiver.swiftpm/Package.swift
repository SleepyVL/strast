// swift-tools-version: 5.9

//iPad receiver as an app package, open it in Xcode on the Mac (Playgrounds can't use the ../.. path)
//Uses the main Strast package so the iPad runs the same code as the Mac, only Sources/ is iPad only

import AppleProductTypes
import PackageDescription

let package = Package(
    name: "Strast Receiver",
    platforms: [
        .iOS("17.0"),
    ],
    products: [
        .iOSApplication(
            name: "Strast Receiver",
            targets: ["StrastReceiverApp"],
            bundleIdentifier: "uk.stewart.strast.receiver",
            teamIdentifier: "", //Pick your team in Xcode the first time
            displayVersion: "1.0",
            bundleVersion: "1",
            appIcon: .placeholder(icon: .tv),
            accentColor: .presetColor(.indigo),
            supportedDeviceFamilies: [
                .pad,
                .phone,
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad])),
            ],
            capabilities: [
                //Without this iOS silently blocks Bonjour and the connection to the Mac
                .localNetwork(
                    purposeString: "Strast looks for your Mac on the local network and receives its screen from it.",
                    bonjourServiceTypes: ["_strast._tcp"]
                ),
            ],
            appCategory: .utilities
        ),
    ],
    dependencies: [
        .package(path: "../.."), //Repo root, the folder has to be called strast
    ],
    targets: [
        .executableTarget(
            name: "StrastReceiverApp",
            dependencies: [
                .product(name: "StrastCore", package: "strast"),
            ],
            path: "Sources"
        ),
    ]
)
