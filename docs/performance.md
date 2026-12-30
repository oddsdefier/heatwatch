# Performance

Benchmarks ran on Apple silicon macOS with about 415 native processes and about 605 total processes using `-O` release builds across 15 to 60 iterations per metric. Every change below stayed in the codebase.

## Sampling pipeline

| Change | Key median impact | Why |
| --- | --- | --- |
| 1. Cache `directAgentMatch` on `ProcessIdentity`, slice paths instead of `URL(fileURLWithPath:)` `lstat`, and match `AgentCatalog` with UTF-8 `memmem` | Warm native replay `11.98 ms` to `1.13 ms`, down 90.6%. Warm full and `ps` replay `14.42 ms` to `3.18 ms`, down 77.9%. Cold cache `17.88 ms` to `7.81 ms`, down 56.3%. Live self-CPU `24.7 ms` to `11.73 ms`, down 52.5%. | 27 of 35 sampled CPU frames sat in Foundation `StringProtocol.range(of:)` and `lstat`. |
| 2. Replace `Foundation.Process` in `readPSFallbackOutput()` with C `posix_spawn` in `hw_read_ps_fallback` and `POSIX_SPAWN_CLOEXEC_DEFAULT` | `hw_read_ps_fallback` `91.64 ms` to `8.51 ms`, down 90.7%. Live full wall `103.81 ms` to `18.26 ms`, down 82.4%. Live self-CPU `11.73 ms` to `5.21 ms`. Child CPU `17.2 ms` to `8.21 ms`, down 52.3%. | 84 ms per tick went to `NSConcreteTask waitUntilExit`, `poll`, and `Thread.sleep(0.005)`. |
| 3. Parse `systemProcesses(excluding:)` and `SamplingCatalog.cpuTime` over UTF-8 bytes and skip `nativePIDs` early | Warm full and `ps` replay `3.22 ms` to `1.45 ms`, down 55.0%. `ps` parse delta `2.06 ms` to `0.31 ms`, down 85.0%. Live self-CPU `5.21 ms` to `3.52 ms`, down 32.4%. | Removed Unicode whitespace scans and `[Substring]` allocations across about 415 skipped native PIDs per tick. |
| 4. Diff symbol, tint, title, and tooltip before mutating `NSStatusBarButton` in `AppDelegate.renderStatusBar` | Stopped allocating unchanged `NSImage(systemSymbolName:)` values and triggering `_updateReplicants` redraws on idle ticks. | Main thread ran `_redrawReplicantSnapshot` every tick even when nothing changed. |

## Cumulative result

Two-run median against the two-run baseline:

| Metric | Baseline | After | Change |
| --- | ---: | ---: | --- |
| `live: sample(full + ps)` wall | `112.2 ms` | `17.4 ms` | `-84.5%`, 6.4 times faster |
| `live: sample(full + ps)` self CPU | `24.7 ms` | `3.6 ms` | `-85.3%`, 6.8 times less CPU |
| `hw: readPSFallbackOutput()` wall | `91.6 ms` | `9.4 ms` | `-89.7%`, 9.7 times faster |
| `replay: sample(full + ps, warm)` | `14.4 ms` | `1.5 ms` | `-89.7%`, 9.7 times faster |
| `replay: sample(native only, warm)` | `11.9 ms` | `1.15 ms` | `-90.3%`, 10.3 times faster |

## Regression guards

- `Tests/HardwareChecks.swift` checks that `hw_read_ps_fallback` emits 7 numeric and `lstart` columns under a 50 ms median across 5 runs.
- `Tests/SamplingEngineChecks.swift` checks UTF-8 `cpuTime` parsing, leading-zero PIDs, extra-column rejection, and zero-syscall `AgentCatalog` parsing.

## Open panel refresh

Measured on 2026-12-23 by drawing six app rows and changing every value across 15 to 40 refreshes per build. Most builds ran twice.

| Change | Before per refresh | After per refresh | Why |
| --- | --- | --- | --- |
| 1. Move `MeterBar` fills and markers with Core Animation | CPU about `270 ms`, instructions about `4050M` | CPU about `43 ms`, down 84%. Instructions about `174M`, down 96%. | SwiftUI bar animation redrew the entire panel each frame. |
| 2. Cache running app paths once per snapshot in `AppActions` | CPU about `42 ms`, instructions about `195M` | CPU about `38 ms`. Instructions about `176M`, down 10%. | Each row repeated disk path lookups. Measured on top of change 1. |

These figures cover the HeatWatch process only because Core Animation runs in WindowServer. WindowServer used `2.6 s` and `2.9 s` per 15 refreshes before, and `3.2 s` twice after. Other apps share WindowServer, so that number is rough.

`StaleBadge` sleeps until a sample is 15 seconds old, then ticks once per second while stale. Its gain is unmeasured. `Tests/UI/Checks.swift` checks meter tracking and empty states, not CPU time.
