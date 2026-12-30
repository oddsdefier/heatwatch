#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
: "${PR_TITLE:?PR_TITLE is required}"
: "${BASE_SHA:?BASE_SHA is required}"
: "${HEAD_SHA:?HEAD_SHA is required}"
PR_BODY=${PR_BODY:-}

tmp=$(mktemp "${TMPDIR:-/tmp}/heatwatch-pr.XXXXXX")
trap 'rm -f "$tmp"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
status=0

printf '%s\n\n%s\n' "$PR_TITLE" "$PR_BODY" | tr -d '\r' > "$tmp"
sh scripts/check-message.sh "$tmp" || status=1

for section in Summary Validation Risks; do
    content=$(awk -v want="## $section" '
        {
            line = $0
            sub(/[ \t]+$/, "", line)
        }
        line == want { inside = 1; next }
        /^## / { inside = 0; in_comment = 0 }
        inside {
            while (1) {
                if (in_comment) {
                    close_pos = index(line, "-->")
                    if (close_pos == 0) { line = ""; break }
                    line = substr(line, close_pos + 3)
                    in_comment = 0
                } else {
                    open_pos = index(line, "<!--")
                    if (open_pos == 0) break
                    before = substr(line, 1, open_pos - 1)
                    rest = substr(line, open_pos + 4)
                    close_pos = index(rest, "-->")
                    if (close_pos == 0) {
                        line = before
                        in_comment = 1
                        break
                    }
                    line = before substr(rest, close_pos + 3)
                }
            }
            print line
        }
    ' "$tmp" | tr -d '[:space:]')
    [ -n "$content" ] || { printf 'The PR needs text under "## %s".\n' "$section" >&2; status=1; }
done

commits=$(git rev-list --no-merges "$BASE_SHA..$HEAD_SHA")
for commit in $commits; do
    git log -1 --format=%B "$commit" | tr -d '\r' > "$tmp"
    sh scripts/check-message.sh "$tmp" || status=1
done
exit "$status"
