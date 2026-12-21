#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
profile="${HOMETUNNEL_NOTARY_PROFILE:-}"
if [[ -n "$profile" && "${HOMETUNNEL_SIGN_IDENTITY:--}" == "-" ]]; then
    echo "Notarization requires a Developer ID Application signing identity." >&2
    exit 1
fi
Scripts/build.sh
cd dist
version="$(plutil -extract CFBundleShortVersionString raw HomeTunnel.app/Contents/Info.plist)"
arch="$(lipo -archs HomeTunnel.app/Contents/MacOS/HomeTunnel)"
archive="HomeTunnel-$version-macOS-$arch.zip"
stage="$(mktemp -d "$PWD/.verify.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
if [[ -n "$profile" ]]; then
    signature="$(codesign -dvv HomeTunnel.app 2>&1)"
    if ! grep -q '^Authority=Developer ID Application:' <<< "$signature"; then
        echo "Refusing to submit a build without a Developer ID Application signature." >&2
        exit 1
    fi
    ditto -c -k --keepParent HomeTunnel.app "$stage/submission.zip"
    xcrun notarytool submit "$stage/submission.zip" --keychain-profile "$profile" --wait
    xcrun stapler staple HomeTunnel.app
fi
ditto -c -k --keepParent HomeTunnel.app "$stage/$archive"
ditto -x -k "$stage/$archive" "$stage/extracted"
copy="$stage/extracted/HomeTunnel.app"
codesign --verify --deep --strict --verbose "$copy"
if [[ -n "$profile" ]]; then
    xcrun stapler validate "$copy"
    spctl --assess --type execute "$copy"
fi
diff -r HomeTunnel.app "$copy"
test "$(lipo -archs "$copy/Contents/MacOS/HomeTunnel")" = "$arch"
widget="$copy/Contents/PlugIns/HomeTunnelWidgets.appex"
codesign --verify --strict --verbose "$widget"
test "$(lipo -archs "$widget/Contents/MacOS/HomeTunnelWidgets")" = "$arch"
for key in CFBundleShortVersionString CFBundleVersion; do
    test "$(plutil -extract "$key" raw "$copy/Contents/Info.plist")" = "$(plutil -extract "$key" raw ../Resources/Info.plist)"
    test "$(plutil -extract "$key" raw "$widget/Contents/Info.plist")" = "$(plutil -extract "$key" raw ../Resources/Info.plist)"
done
mv "$stage/$archive" "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
