#!/bin/sh
set -eu
cd "$(dirname "$0")"
# SwiftPM stamps the minimum macOS version as the SDK version. Stamp the real SDK instead.
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
build_release() {
    swift build -c release -Xcc -Wall -Xcc -Wextra -Xcc -Werror \
        -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete \
        -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$sdk_version" "$@"
}
if [ "${1:-}" = --core-only ]; then
    build_release --product HeatWatchCore
    exit 0
fi
build_release
bin_dir=$(swift build -c release --show-bin-path)
app_dir="$PWD/.build/HeatWatch.app"
rm -rf "$app_dir"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$bin_dir/HeatWatch" "$app_dir/Contents/MacOS/HeatWatch"
cp Resources/Info.plist "$app_dir/Contents/Info.plist"
cp Resources/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"
/usr/bin/plutil -lint "$app_dir/Contents/Info.plist"
# macOS ties Launch at login to this requirement. The ad hoc default changes on each build.
bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$app_dir/Contents/Info.plist")
/usr/bin/codesign --force --sign - -r="designated => identifier \"$bundle_id\"" "$app_dir"
/usr/bin/codesign --verify --strict "$app_dir"
printf '\nBuilt: %s\n' "$app_dir"
