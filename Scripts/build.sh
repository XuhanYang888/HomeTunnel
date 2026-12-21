#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/.stage.XXXXXXXX")"
app="$stage/HomeTunnel.app"
trap 'rm -rf "$stage"' EXIT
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
# Reuse the same signing identity across updates when one is available.
sign=(--force --sign "${HOMETUNNEL_SIGN_IDENTITY:--}")
if [[ -n "${HOMETUNNEL_NOTARY_PROFILE:-}" ]]; then
    sign+=(--options runtime --timestamp)
fi
widget="$app/Contents/PlugIns/HomeTunnelWidgets.appex"
mkdir -p "$widget/Contents/MacOS" "$widget/Contents/Resources"
cp Widgets/Info.plist "$widget/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion; do
    plutil -insert "$key" -string "$(plutil -extract "$key" raw Resources/Info.plist)" "$widget/Contents/Info.plist"
done
swiftc -parse-as-library Sources/HomeTunnel/Landscape.swift Scripts/WidgetArt.swift -o "$stage/widget-art"
"$stage/widget-art" "$widget/Contents/Resources"
cp "$widget/Contents/Resources/"*.png "$app/Contents/Resources/"
# WidgetKit connects through NSExtensionMain. Entering the Swift main
# directly can exit before macOS requests the gallery descriptors.
swiftc -parse-as-library -application-extension -O -target "$(uname -m)-apple-macos$minimum" \
    Sources/HomeTunnel/{WidgetSnapshot,WidgetViews}.swift Widgets/*.swift "${link_sdk[@]}" -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$widget/Contents/MacOS/HomeTunnelWidgets"
xcrun strip -S "$widget/Contents/MacOS/HomeTunnelWidgets"
codesign "${sign[@]}" --identifier app.hometunnel.mac.widgets --entitlements Widgets/Widgets.entitlements "$widget"
codesign "${sign[@]}" --identifier app.hometunnel.mac "$app"
codesign --verify --deep --strict --verbose "$app"
destination="$PWD/dist/HomeTunnel.app"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
echo "$destination"
