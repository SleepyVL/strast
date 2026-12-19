#!/bin/bash
#Wraps strast-send and strast-receive in proper macOS app bundles in build/
#A bundle gets its own permissions, Info.plist and signature, a bare executable run from Terminal borrows Terminal's
#Signing with the same certificate each time stops macOS asking for permissions again after every rebuild
#Uses a free self-signed "Strast Local Signing" certificate (see the README), or set STRAST_SIGNING_IDENTITY to use another one
#Usage:
#  scripts/build-apps.sh
#  STRAST_SIGNING_IDENTITY="My Certificate" scripts/build-apps.sh

set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="1.0"
OUT="build"
SIGNING_NAME="${STRAST_SIGNING_IDENTITY:-Strast Local Signing}"

echo "Building release binaries"
swift build -c release
BIN="$(swift build -c release --show-bin-path)"

#Finds the certificate by name, "not trusted" is fine for a self-signed one since codesign only needs the key
SIGNING_ID=$(security find-identity -p codesigning 2>/dev/null \
    | awk -v name="\"$SIGNING_NAME\"" 'index($0, name) { print $2; exit }')

sign()
{
    #--options runtime turns on the hardened runtime (stops code being injected into the app)
    #No entitlements needed since it isn't sandboxed and the permission prompts cover networking and screen capture
    if [ -n "$SIGNING_ID" ]; then
        codesign --force --sign "$SIGNING_ID" --options runtime "$1"
    else
        codesign --force --sign - --options runtime "$1"
    fi
}

#make_app NAME EXECUTABLE BUNDLE_ID EXTRA_PLIST_KEYS
make_app()
{
    local name="$1"
    local executable="$2"
    local bundle_id="$3"
    local extra="$4"
    local bundle="$OUT/$name.app"

    echo "Making $bundle"
    rm -rf "$bundle"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
    cp "$BIN/$executable" "$bundle/Contents/MacOS/$executable"

    cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$name</string>
    <key>CFBundleDisplayName</key><string>$name</string>
    <key>CFBundleIdentifier</key><string>$bundle_id</string>
    <key>CFBundleExecutable</key><string>$executable</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <!-- Shown when macOS asks for Local Network permission. -->
    <key>NSLocalNetworkUsageDescription</key>
    <string>Strast uses the local network to stream the screen between your Mac and your other devices.</string>
    <!-- The Bonjour service types the app advertises or looks for. -->
    <key>NSBonjourServices</key>
    <array>
        <string>_strast._tcp</string>
    </array>
$extra
</dict>
</plist>
PLIST

    sign "$bundle"
}

mkdir -p "$OUT"

#The sender has no windows so it's an agent app with no Dock icon
#There's no plist key for the Screen Recording prompt text, macOS uses its own wording
make_app "Strast Sender" "strast-send" "uk.stewart.strast.sender" \
"    <key>LSUIElement</key><true/>"

make_app "Strast Receiver" "strast-receive" "uk.stewart.strast.mac-receiver" \
"    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>"

echo
if [ -n "$SIGNING_ID" ]; then
    echo "Signed with \"$SIGNING_NAME\", so permissions carry over between builds."
else
    echo "No \"$SIGNING_NAME\" certificate found, so the apps are signed ad hoc."
    echo "macOS will ask for permissions again after every build. See the README"
    echo "for making a free signing certificate."
fi
echo
echo "Run them with scripts/run-app.sh, for example:"
echo "  scripts/run-app.sh sender --bitrate 30"
echo "  scripts/run-app.sh receiver"
