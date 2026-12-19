#!/bin/bash
#Checks the iPad code compiles without Xcode
#The Command Line Tools have no iOS SDK, but Mac Catalyst in the macOS SDK is close enough to catch nearly every mistake
#This only typechecks, making the actual app needs Xcode (see the README)

set -euo pipefail
cd "$(dirname "$0")/.."

SDK="$(xcrun --sdk macosx --show-sdk-path)"
TARGET="arm64-apple-ios17.0-macabi"
OUT="$(mktemp -d -t strast-ios-check)"
trap 'rm -rf "$OUT"' EXIT

#Catalyst's UIKit and SwiftUI are in an "iOSSupport" folder in the macOS SDK
FLAGS=(
    -target "$TARGET"
    -sdk "$SDK"
    -swift-version 5
    -Fsystem "$SDK/System/iOSSupport/System/Library/Frameworks"
    -I "$SDK/System/iOSSupport/usr/lib/swift"
)

echo "Compiling StrastCore for iOS (Mac Catalyst)"
swiftc "${FLAGS[@]}" -parse-as-library -emit-module -module-name StrastCore \
    -emit-module-path "$OUT/StrastCore.swiftmodule" \
    $(find Sources/StrastCore -name '*.swift')

echo "Typechecking the iPad app"
swiftc "${FLAGS[@]}" -parse-as-library -typecheck -I "$OUT" \
    $(find Apps/StrastReceiver.swiftpm/Sources -name '*.swift')

echo "OK: StrastCore and the iPad app compile for iOS (checked as Mac Catalyst)"
