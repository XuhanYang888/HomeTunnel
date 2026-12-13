#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
app="$PWD/dist/HomeTunnel.app"
swift build --disable-sandbox --cache-path .build/cache -c release --product HomeTunnel "${link_sdk[@]}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/HomeTunnel.iconset
cp Resources/Info.plist "$app/Contents/Info.plist"
cp .build/release/HomeTunnel "$app/Contents/MacOS/HomeTunnel"
# Omit debug symbols and local build paths from the distributed executable.
xcrun strip -S "$app/Contents/MacOS/HomeTunnel"
swiftc -parse-as-library Scripts/Icon.swift -o .build/create-icon
.build/create-icon
iconutil -c icns .build/HomeTunnel.iconset -o "$app/Contents/Resources/HomeTunnel.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --identifier app.hometunnel.mac "$app"
codesign --verify --strict --verbose "$app"
echo "$app"
