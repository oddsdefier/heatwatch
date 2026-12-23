#!/bin/sh
# Check a PR. Needs PR_TITLE, PR_BODY, BASE_SHA, and HEAD_SHA.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp "${TMPDIR:-/tmp}/heatwatch-pr.XXXXXX")
trap 'rm -f "$tmp"' EXIT HUP INT TERM
status=0

printf '%s\n\n%s\n' "$PR_TITLE" "$PR_BODY" | tr -d '\r' > "$tmp"
sh scripts/check-message.sh "$tmp" || status=1

for section in Summary Validation Risks; do
    content=$(awk -v want="## $section" '
        $0 == want { inside = 1; next }
        /^## / { inside = 0 }
        inside && !/^<!--.*-->$/ { print }
    ' "$tmp" | tr -d '[:space:]')
    [ -n "$content" ] || { printf 'The PR needs text under "## %s".\n' "$section" >&2; status=1; }
done

commits=$(git rev-list --no-merges "$BASE_SHA..$HEAD_SHA")
for commit in $commits; do
    git log -1 --format=%B "$commit" > "$tmp"
    sh scripts/check-message.sh "$tmp" || status=1
done
exit "$status"
