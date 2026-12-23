#!/bin/sh
# Check a commit message or PR title and body. Usage: check-message.sh FILE
# The Git hook and CI both use this file, so the rules stay in one place.
set -eu
file=${1:?usage: check-message.sh FILE}
types='feat|fix|docs|style|refactor|test|chore|ci|build|perf'
tools='aider|anthropic|chatgpt|claude|cline|codex|copilot|cursor|gemini|grok|openai|windsurf'

fail() {
    printf 'Invalid message: %s\n  %s\n\n' "$1" "$subject" >&2
    printf 'Use: type(scope): lowercase description\nTypes: %s\n' "$types" >&2
    printf 'Example: fix(sensors): show unavailable when a read fails\n' >&2
    exit 1
}

subject=$(head -n 1 "$file")

# Block credit lines only. HeatWatch detects AI tools, so their names are valid text.
if grep -Eiq "^[^[:alnum:]]*(co-authored-by|signed-off-by|made[- ]with|claude-session)[: ].*($tools|https?://)|(generated|written|created) (by|with) .{0,3}($tools)|https?://claude\.ai/code|noreply@anthropic\.com" "$file"; then
    fail "remove the AI or tool credit."
fi

case $subject in
    "Merge "* | "Revert \""* | "fixup! "* | "squash! "*) exit 0 ;;
esac

printf '%s\n' "$subject" | LC_ALL=C grep -Eq "^($types)(\([a-z0-9-]+\))?!?: [^ ]" ||
    fail "the subject must follow Conventional Commits."
if printf '%s\n' "$subject" | LC_ALL=C grep -q '[A-Z]'; then fail "the subject must be lowercase."; fi
[ "${#subject}" -le 72 ] || fail "the subject is longer than 72 characters."
case $subject in *.) fail "the subject must not end with a period." ;; esac
if [ -n "$(sed -n 2p "$file")" ]; then
    case $(sed -n 2p "$file") in "#"*) ;; *) fail "leave line 2 empty." ;; esac
fi
