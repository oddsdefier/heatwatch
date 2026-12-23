#!/bin/sh
# Check that a release tag matches the source version and points to a commit on main.
set -eu
cd "$(dirname "$0")/.."
tag=${1:?usage: check-release.sh vX.Y.Z}

fail() { printf 'Release check failed: %s\n' "$1" >&2; exit 1; }

printf '%s\n' "$tag" | grep -Eqx 'v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)' ||
    fail "the tag must look like v1.2.3."
version=${tag#v}

commit=$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}") || fail "tag $tag does not exist."
[ "$commit" = "$(git rev-parse HEAD)" ] || fail "$tag is not the checked-out commit."
git merge-base --is-ancestor "$commit" refs/remotes/origin/main || fail "$tag is not on main."

plist_version=$(python3 -c 'import plistlib
print(plistlib.load(open("Resources/Info.plist", "rb"))["CFBundleShortVersionString"])')
[ "$plist_version" = "$version" ] || fail "Info.plist has version $plist_version."
grep -Fq "?? \"$version\"" Sources/HeatWatchCore/Sharing.swift ||
    fail "Sharing.swift has a different fallback version."

printf 'Release check passed: %s at %s.\n' "$tag" "$commit"
