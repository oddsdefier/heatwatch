# HeatWatch thermal-safe shell defaults for AI coding agents and local models.
# Source in ~/.zshrc or before an agent session:
#   source /path/to/heatwatch/scripts/guardrails/heatwatch-agent-env.sh
#   hw_apply_caps

_heatwatch_bin() {
    local cand
    cand=$(command -v heatwatch 2>/dev/null || true)
    case "$cand" in
        /*)
            if [ -f "$cand" ] && [ -x "$cand" ]; then
                printf '%s\n' "$cand"
                return 0
            fi
            ;;
    esac
    if [ -n "${HOME:-}" ] && [ -f "$HOME/Applications/HeatWatch.app/Contents/MacOS/HeatWatch" ] && [ -x "$HOME/Applications/HeatWatch.app/Contents/MacOS/HeatWatch" ]; then
        printf '%s\n' "$HOME/Applications/HeatWatch.app/Contents/MacOS/HeatWatch"
        return 0
    fi
    return 1
}

hw_apply_caps() {
    local hw_bin budget_json workers
    hw_bin=$(_heatwatch_bin) || {
        echo "heatwatch binary not found on PATH or ~/Applications/HeatWatch.app" >&2
        return 1
    }
    budget_json=$("$hw_bin" budget 2>/dev/null) || true
    workers=$(printf '%s' "$budget_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); w=d.get("recommendedWorkers") if isinstance(d, dict) else None; print(2 if not isinstance(w, int) or isinstance(w, bool) else max(1, min(w, 4)))' 2>/dev/null || printf '2')
    case "$workers" in
        1|2|3|4) ;;
        *) workers=2 ;;
    esac
    export MAKEFLAGS="-j${workers}"
    export CARGO_BUILD_JOBS="${workers}"
    export UV_THREADPOOL_SIZE="${workers}"
    export OLLAMA_NUM_PARALLEL=1
    export OLLAMA_MAX_LOADED_MODELS=1
    export OLLAMA_KEEP_ALIVE=5m
    echo "HeatWatch caps applied: workers=${workers}, OLLAMA_NUM_PARALLEL=1, OLLAMA_MAX_LOADED_MODELS=1"
}

hwrun() {
    local hw_bin
    hw_bin=$(_heatwatch_bin) || {
        echo "heatwatch binary not found on PATH or ~/Applications/HeatWatch.app" >&2
        return 1
    }
    "$hw_bin" run -- "$@"
}
