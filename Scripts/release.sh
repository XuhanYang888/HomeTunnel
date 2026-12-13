#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
Scripts/build.sh
cd dist
version="$(plutil -extract CFBundleShortVersionString raw HomeTunnel.app/Contents/Info.plist)"
arch="$(lipo -archs HomeTunnel.app/Contents/MacOS/HomeTunnel)"
archive="HomeTunnel-$version-macOS-$arch.zip"
ditto -c -k --norsrc --keepParent HomeTunnel.app "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
