# Source from the project root. Keep compiler caches inside the project.
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
export SWIFT_MODULECACHE_PATH="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

# Some command-line SwiftPM builds otherwise record the deployment target as
# the linked SDK, causing AppKit to use its older presentation and controls.
minimum="$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)"
sdk="$(xcrun --sdk macosx --show-sdk-version)"
link_sdk=(-Xlinker -platform_version -Xlinker macos -Xlinker "$minimum" -Xlinker "$sdk")
