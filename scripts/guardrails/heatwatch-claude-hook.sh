#!/bin/sh
# HeatWatch PreToolUse thermal guardrail for Claude Code Bash tool calls.
# Never logs or persists command arguments. Fails open if HeatWatch binary is absent.
#
# Install in ~/.claude/settings.json under hooks.PreToolUse:
# {
#   "matcher": "Bash",
#   "hooks": [{ "type": "command", "command": "/path/to/heatwatch/scripts/guardrails/heatwatch-claude-hook.sh" }]
# }
set -eu

find_heatwatch() {
    if command -v heatwatch >/dev/null 2>&1; then
        command -v heatwatch
        return 0
    fi
    if [ -x "$HOME/Applications/HeatWatch.app/Contents/MacOS/HeatWatch" ]; then
        printf '%s\n' "$HOME/Applications/HeatWatch.app/Contents/MacOS/HeatWatch"
        return 0
    fi
    repo_bin="$(cd "$(dirname "$0")/../.." && pwd)/.build/HeatWatch.app/Contents/MacOS/HeatWatch"
    if [ -x "$repo_bin" ]; then
        printf '%s\n' "$repo_bin"
        return 0
    fi
    return 1
}

hw_bin=$(find_heatwatch) || exit 0

set +e
budget_json=$("$hw_bin" budget 2>/dev/null)
code=$?
set -e

case "$code" in
    0)
        exit 0
        ;;
    30)
        printf 'HeatWatch thermal guardrail: macOS heat pressure is Critical. Pause heavy commands until the Mac cools.\n' >&2
        exit 2
        ;;
    20)
        # Wait briefly for cooldown before blocking.
        if "$hw_bin" gate --max-temp 85 --wait --timeout 45 >/dev/null 2>&1; then
            exit 0
        fi
        printf 'HeatWatch thermal guardrail: CPU stayed over thermal cooldown limit. Retry sequentially or wrap with heatwatch run.\n' >&2
        exit 2
        ;;
    10)
        workers=$(printf '%s' "$budget_json" | python3 -c 'import json,sys; w=json.load(sys.stdin).get("recommendedWorkers"); print(2 if w is None else max(1, w))' 2>/dev/null || printf '2')
        printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"HeatWatch thermal budget is reduced. Cap build/test concurrency to %s workers (e.g. -j %s, --maxWorkers %s) or wrap heavy steps with heatwatch run."}}\n' "$workers" "$workers" "$workers"
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
