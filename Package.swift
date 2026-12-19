// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "Strast",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "StrastCore", targets: ["StrastCore"]), //Shared code, the iPad app uses it too
        .executable(name: "strast-send", targets: ["strast-send"]), //Captures the screen and streams it
        .executable(name: "strast-receive", targets: ["strast-receive"]), //Mac receiver, shows it fullscreen
    ],
    targets: [
        .target(name: "StrastCore"),
        .executableTarget(name: "strast-send", dependencies: ["StrastCore"]),
        .executableTarget(name: "strast-receive", dependencies: ["StrastCore"]),
        .testTarget(name: "StrastCoreTests", dependencies: ["StrastCore"]),
    ],
    //Swift 5 on purpose. Swift 6's strict checks fight the frameworks that call back on their own threads,
    //so instead each class keeps its state on one serial DispatchQueue to stay safe
    swiftLanguageModes: [.v5]
)
