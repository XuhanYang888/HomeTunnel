#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
out="$PWD/.build/widget-preview"
mkdir -p "$out"
swiftc -parse-as-library Sources/HomeTunnel/Landscape.swift Scripts/WidgetArt.swift -o "$out/generate"
"$out/generate" "$out"
swiftc -parse-as-library Sources/HomeTunnel/WidgetSnapshot.swift Sources/HomeTunnel/WidgetViews.swift Scripts/WidgetPreview.swift -o "$out/preview"
"$out/preview" "$PWD/.build/widgets.png"
