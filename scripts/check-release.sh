#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tag=${1:?usage: check-release.sh vX.Y.Z}

fail() { printf 'Release check failed: %s\n' "$1" >&2; exit 1; }

printf '%s\n' "$tag" | LC_ALL=C awk '
    NR == 1 && /^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/ { ok = 1 }
    END { exit !(ok && NR == 1) }
' || fail "the tag must look like v1.2.3."
version=${tag#v}

commit=$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}") || fail "tag $tag does not exist."
[ "$commit" = "$(git rev-parse HEAD)" ] || fail "$tag is not the checked-out commit."
git merge-base --is-ancestor "$commit" refs/remotes/origin/main || fail "$tag is not on main."

plist_version=$(python3 -c 'import plistlib
with open("Resources/Info.plist", "rb") as f:
    print(plistlib.load(f).get("CFBundleShortVersionString", ""))')
[ "$plist_version" = "$version" ] || fail "Info.plist has version $plist_version."
grep -Fq "?? \"$version\"" Sources/HeatWatchCore/Sharing.swift ||
    fail "Sharing.swift has a different fallback version."

printf 'Release check passed: %s at %s.\n' "$tag" "$commit"
