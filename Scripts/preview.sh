#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
source Scripts/env.sh
swift build --disable-sandbox --cache-path .build/cache "${link_sdk[@]}"
.build/debug/HomeTunnel --preview
