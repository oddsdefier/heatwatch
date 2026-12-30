#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

if [ "$#" -gt 1 ]; then
    printf 'Usage: test.sh [--with-app|--ui-only]\n' >&2
    exit 2
fi
case "${1:-}" in
    ""|--with-app|--ui-only) ;;
    *)
        printf 'Usage: test.sh [--with-app|--ui-only]\n' >&2
        exit 2
        ;;
esac

if [ "${1:-}" = --with-app ]; then
    sh build.sh
else
    sh build.sh --core-only
fi
bin_dir=$(swift build -c release --show-bin-path)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/heatwatch-tests.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

# Swift Build places modules beside the archive. Older SwiftPM uses Modules/.
run_checks() {
    swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
        -whole-module-optimization -I Sources/Hardware/include -I "$bin_dir" -I "$bin_dir/Modules" \
        "$@" "$bin_dir/libHeatWatchCore.a" -framework IOKit -framework CoreFoundation \
        -o "$scratch/checks"
    "$scratch/checks"
}

if [ "${1:-}" != --ui-only ]; then
    run_checks Tests/*.swift
fi
# Metal aborts when it renders these views on the hosted Intel runner.
if [ "${SKIP_UI_CHECKS:-0}" = 1 ]; then
    echo "SKIPPED native UI checks: SKIP_UI_CHECKS=1."
else
    run_checks -D HEATWATCH_UI_CHECKS Sources/HeatWatch/*.swift Tests/UI/*.swift
fi
