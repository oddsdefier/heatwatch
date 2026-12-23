#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Metal aborts when it renders these views on the hosted Intel runner.
if [ "${SKIP_UI_CHECKS:-0}" = 1 ]; then
    echo "SKIPPED native UI checks: SKIP_UI_CHECKS=1."
    exit 0
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/heatwatch-ui.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

printf 'module Hardware {\n header "%s/Sources/Hardware/include/Hardware.h"\n export *\n}\n' "$PWD" \
    > "$scratch/module.modulemap"

xcrun clang -Wall -Wextra -Werror -I Sources/Hardware/include \
    -c Sources/Hardware/Hardware.c -o "$scratch/Hardware.o"

swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -parse-as-library -whole-module-optimization -emit-module -emit-object \
    -module-name HeatWatchCore \
    -I "$scratch" \
    Sources/HeatWatchCore/*.swift \
    -emit-module-path "$scratch/HeatWatchCore.swiftmodule" \
    -o "$scratch/HeatWatchCore.o"

swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -D HEATWATCH_UI_CHECKS \
    -I "$scratch" \
    Sources/HeatWatch/*.swift Tests/UI/*.swift \
    "$scratch/HeatWatchCore.o" "$scratch/Hardware.o" \
    -framework IOKit -framework CoreFoundation \
    -o "$scratch/checks"

"$scratch/checks"
