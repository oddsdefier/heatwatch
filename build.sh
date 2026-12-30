#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$#" -gt 1 ]; then
    printf 'Usage: build.sh [--core-only]\n' >&2
    exit 2
fi
case "${1:-}" in
    ""|--core-only) ;;
    *)
        printf 'Usage: build.sh [--core-only]\n' >&2
        exit 2
        ;;
esac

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
mkdir -p "$PWD/.build"
stage_dir=$(mktemp -d "$PWD/.build/HeatWatch.app.stage.XXXXXX")
trap 'rm -rf "$stage_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

staged_app="$stage_dir/HeatWatch.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"
cp "$bin_dir/HeatWatch" "$staged_app/Contents/MacOS/HeatWatch"
cp Resources/Info.plist "$staged_app/Contents/Info.plist"
cp Resources/AppIcon.icns "$staged_app/Contents/Resources/AppIcon.icns"
/usr/bin/plutil -lint "$staged_app/Contents/Info.plist"
# macOS ties Launch at login to this requirement. The ad hoc default changes on each build.
bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$staged_app/Contents/Info.plist")
/usr/bin/codesign --force --sign - -r="designated => identifier \"$bundle_id\"" "$staged_app"
/usr/bin/codesign --verify --strict "$staged_app"

app_dir="$PWD/.build/HeatWatch.app"
rm -rf "$app_dir"
mv "$staged_app" "$app_dir"
printf '\nBuilt: %s\n' "$app_dir"
