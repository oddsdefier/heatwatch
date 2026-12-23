# HeatWatch thermal-safe shell defaults for AI coding agents and local models.
# Source in ~/.zshrc or before an agent session:
#   source /path/to/heatwatch/scripts/guardrails/heatwatch-agent-env.sh
#   hw_apply_caps

_heatwatch_bin() {
    if command -v heatwatch >/dev/null 2>&1; then
        command -v heatwatch
        return 0
    fi
    if [ -x "$HOME/Applications/HeatWatch.app/Contents/MacOS/HeatWatch" ]; then
        printf '%s\n' "$HOME/Applications/HeatWatch.app/Contents/MacOS/HeatWatch"
        return 0
    fi
    return 1
}

hw_apply_caps() {
    hw_bin=$(_heatwatch_bin) || {
        echo "heatwatch binary not found on PATH or ~/Applications/HeatWatch.app" >&2
        return 1
    }
    workers=$("$hw_bin" budget 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); w=d.get("recommendedWorkers"); print(2 if w is None else max(1, min(w, 4)))' 2>/dev/null || echo 2)
    export MAKEFLAGS="-j${workers}"
    export CARGO_BUILD_JOBS="${workers}"
    export UV_THREADPOOL_SIZE="${workers}"
    export OLLAMA_NUM_PARALLEL=1
    export OLLAMA_MAX_LOADED_MODELS=1
    export OLLAMA_KEEP_ALIVE=5m
    echo "HeatWatch caps applied: workers=${workers}, OLLAMA_NUM_PARALLEL=1, OLLAMA_MAX_LOADED_MODELS=1"
}

hwrun() {
    hw_bin=$(_heatwatch_bin) || {
        echo "heatwatch binary not found on PATH or ~/Applications/HeatWatch.app" >&2
        return 1
    }
    "$hw_bin" run -- "$@"
}
