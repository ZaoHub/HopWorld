#!/bin/bash
# macOS 15.4+ with Xcode. Pass a built .appex's Contents/Resources to verify a packaged extension.
set -euo pipefail
cd "$(dirname "$0")/../.."
node Scripts/Tests/check_safari_location.cjs
resources="${1:-$PWD/HopWorldSafariLocation/Resources}"
mkdir -p "$PWD/build"
work="$(mktemp -d "$PWD/build/hopworld-webkit.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library HopWorldSafariLocation/SafariLocationExchange.swift \
    Scripts/Tests/check_safari_receipt.swift -o "$work/receipt"
"$work/receipt" "$work"
app="$work/Fixture.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
<key>CFBundlePackageType</key><string>APPL</string><key>CFBundleIdentifier</key><string>com.hopworld.fixture.webextension</string>
<key>CFBundleExecutable</key><string>Fixture</string><key>LSUIElement</key><true/></dict></plist>
PLIST
xcrun clang -fobjc-arc -fblocks -framework WebKit -framework AppKit -mmacosx-version-min=15.4 \
    Scripts/Tests/check_safari_webkit.m -o "$app/Contents/MacOS/Fixture"
# The ungranted fixture cannot present Safari's prompt, so native geolocation denies.
denied="$work/denied"
mkdir "$denied"
cp "$resources"/{manifest.json,background.js,bridge.js} "$denied/"
{
    echo "'use strict';Geolocation.prototype.getCurrentPosition=function(success,error){error?.({code:1});};Geolocation.prototype.watchPosition=function(success,error){error?.({code:1});return -1;};"
    cat "$resources/location.js"
} > "$denied/location.js"
"$app/Contents/MacOS/Fixture" "$denied"

# Add a permission stub only in the disposable copy, in both content script worlds.
mock="$work/granted"
mkdir "$mock"
cp "$resources"/{manifest.json,background.js} "$mock/"
for name in location.js bridge.js; do
    echo "'use strict';Object.defineProperty(navigator, 'permissions', {value:{query:async()=>Object.assign(new EventTarget(),{state:'granted'})}});" > "$mock/$name"
    cat "$resources/$name" >> "$mock/$name"
done
"$app/Contents/MacOS/Fixture" "$mock" grant
