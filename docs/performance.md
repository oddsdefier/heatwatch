# HeatWatch Performance Ledger

Measured on Apple Silicon macOS with ~415 native processes and ~605 total processes (`-O` release build, 15–60 iterations per metric).

## Sampling Pipeline Ledger

| Optimization | Baseline → After (Median) | Verdict | Why |
|---|---|---|---|
| 1. Cache `directAgentMatch` on `ProcessIdentity`, replace `URL(fileURLWithPath:)` `lstat` with pure slicing, replace Foundation Unicode `String.contains` with UTF-8 `memmem` in `AgentCatalog` | Warm replay (native): `11.98ms → 1.13ms` (−90.6%)<br>Warm replay (full+ps): `14.42ms → 3.18ms` (−77.9%)<br>Cold cache: `17.88ms → 7.81ms` (−56.3%)<br>Live full self-CPU: `24.7ms → 11.73ms` (−52.5%) | **Kept** | `sample` profile showed 27/35 CPU frames inside Foundation `StringProtocol.range(of:)` + `lstat()` from un-cached `AgentCatalog.match` inside `resolveAgentOwner`. |
| 2. Replace `Foundation.Process` (`NSTask`) in `readPSFallbackOutput()` with bounded C `posix_spawn` (`hw_read_ps_fallback`, `POSIX_SPAWN_CLOEXEC_DEFAULT`) | `hw_read_ps_fallback`: `91.64ms → 8.51ms` (−90.7%)<br>Live full sample wall: `103.81ms → 18.26ms` (−82.4%)<br>Live full self-CPU: `11.73ms → 5.21ms`<br>Child CPU: `17.2ms → 8.21ms` (−52.3%) | **Kept** | `sample` profile showed 84ms/tick in `NSConcreteTask waitUntilExit` + `poll` + `Thread.sleep(0.005)`. |
| 3. Fast UTF-8 byte parser for `systemProcesses(excluding:)` and `SamplingCatalog.cpuTime` (skip `nativePIDs` before scanning the rest of each line) | Warm replay (full+ps): `3.22ms → 1.45ms` (−55.0%)<br>PS parse delta: `2.06ms → 0.31ms` (−85.0%)<br>Live full self-CPU: `5.21ms → 3.52ms` (−32.4%) | **Kept** | Eliminated Unicode `Character.isWhitespace` scans and `[Substring]` allocations across ~415 skipped native PIDs per tick. |
| 4. Diff status-bar symbol, tint, title, and tooltip before mutating `NSStatusBarButton` in `AppDelegate.renderStatusBar` | Eliminates unchanged `NSImage(systemSymbolName:)` allocations and AppKit `_updateReplicants` redraws on idle ticks | **Kept** | `sample` profile showed main-thread `_redrawReplicantSnapshot` work every tick even when displayed text/icon did not change. |

## Cumulative Result (2-run median vs 2-run baseline)

| Metric | Baseline | After | Change |
|---|---:|---:|---|
| `live: sample(full + ps)` wall | `112.2ms` | `17.4ms` | **−84.5% (6.4× faster)** |
| `live: sample(full + ps)` self CPU | `24.7ms` | `3.6ms` | **−85.3% (6.8× less CPU)** |
| `hw: readPSFallbackOutput()` wall | `91.6ms` | `9.4ms` | **−89.7% (9.7× faster)** |
| `replay: sample(full + ps, warm)` | `14.4ms` | `1.5ms` | **−89.7% (9.7× faster)** |
| `replay: sample(native only, warm)` | `11.9ms` | `1.15ms` | **−90.3% (10.3× faster)** |

## Regression Guards

- `Tests/HardwareChecks.swift`: verifies `hw_read_ps_fallback` output format (strictly 7 numeric/`lstart` columns) and enforces a `< 50ms` median latency budget across 5 runs (catches any `NSTask` regression).
- `Tests/SamplingEngineChecks.swift`: verifies UTF-8 `cpuTime` parser, leading-zero PID handling, extra-column rejection, and `AgentCatalog` zero-syscall bundle parsing.

## Open Panel Refresh (2026-12-23)

A benchmark drew the panel with six app rows and changed every value on each refresh. It ran 15–40 refreshes per build, and most builds ran twice.

| Change | Before → After, per refresh | Verdict | Why |
|---|---|---|---|
| 1. `MeterBar` moves the bars with Core Animation | CPU: `~270ms → ~43ms` (−84%)<br>Instructions: `~4050M → ~174M` (−96%) | **Kept** | A SwiftUI bar animation redrew the whole panel on each frame. |
| 2. `AppActions` looks up running app paths once per snapshot | CPU: `~42ms → ~38ms`<br>Instructions: `~195M → ~176M` (−10%) | **Kept** | Each row repeated the same path lookups on disk. Measured on top of change 1. |

- These numbers cover the HeatWatch process only. Core Animation draws the motion in WindowServer.
- WindowServer used 2.6s and 2.9s of CPU before, and 3.2s twice after, per 15 refreshes. Other apps share that process, so this is a rough reading.
- `StaleBadge` sleeps until the sample is 15s old, then ticks each second only while stale. Its own gain is not measured.
- `Tests/UI/Checks.swift` verifies that a meter follows its value and empties when the value is unavailable. It does not measure CPU.
