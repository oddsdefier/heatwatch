# Architecture

HeatWatch is a Swift package with three targets and no third-party dependencies. `Hardware` is a small C library for AppleSMC and kernel reads, `HeatWatchCore` holds the Swift 6 logic without AppKit or SwiftUI, and `HeatWatch` is the macOS menu-bar app. The package links Apple system frameworks only.

Read [GLOSSARY.md](../GLOSSARY.md) for canonical terms.

## Data flow

1. `Monitor` in `Sources/HeatWatch/App.swift` schedules samples from `MonitorCore` and `Preferences.samplingProfile`.
2. `SamplingWorker` serializes `SamplingEngine` calls inside an actor.
3. `LiveHardwareAdapter` implements `HardwareAdapter` with `Hardware.c`, `sysctl`, `ProcessInfo`, and a numeric `/bin/ps` fallback with a 2-second limit.
4. `SamplingEngine` produces a `SampleObservation` that pairs an export-safe `Snapshot` with a non-`Encodable` `ControlIndex`.
5. `MonitorCore` handles wake generation fencing, refresh coalescing, 60-minute history retention, hidden-panel render deferral, and alerts.
6. `Dashboard.swift` renders projections from `ThermalAssessment` and routes row actions through `AppActions` to `ProcessController`.
7. `HeatWatchCLI` runs `budget`, `status`, `agents`, `inspect`, `gate`, `run`, and `--diagnose` behind `CLIAdapter` without AppKit.

## Targets and modules

### `Sources/Hardware`

| File | Responsibility |
| --- | --- |
| `Hardware.h`, `Hardware.c` | Read-only AppleSMC protocol with 8 decoders and a negative key cache, battery and power telemetry, memory pressure, CPU topology, active-core clock speed from `libIOReport`, `RUSAGE_INFO_V4` counters, `ppid` and `pgid` trees, birth-verified signaling, and `PRIO_DARWIN_BG` throttling. |

### `Sources/HeatWatchCore`

| File | Responsibility |
| --- | --- |
| `Models.swift` | Export-safe telemetry types, `ThermalPressure`, `MemoryPressure`, non-`Encodable` `ControlIndex` and `SampleObservation`, preferences, and `MonotonicClock`. |
| `ThermalAssessment.swift` | `HeatStatus`, `ThermalBudget`, `GateResult`, `HeatScale`, 60-second slope, `macOS system` rollups, and chip-normalized projections. |
| `AgentCatalog.swift`, `AgentAdvisor.swift` | Zero-argument classification for AI coding agents, AI IDEs, and local models, plus chip-aware worker caps and guardrail snippets. |
| `SamplingEngine.swift` | SMC reconnects, fanless caching, identity eviction, `/bin/ps` parsing, 30-second rolling windows, tree and agent grouping, and orphan detection. |
| `ProcessController.swift` | Actor behind `ProcessAdapter` that builds fixed-point `ProcessTree` scopes and runs E-core throttling, pause, resume, graceful stop, freeze-rescan-kill, and force override. |
| `MonitorCore.swift` | `MonitorCore`, `ThermalAlertEngine` for pressure, 120-second hot, and 300-second orphan alerts with a 600-second cooldown, and `HoldTimer`. |
| `AgentGuard.swift` | Opt-in automatic throttling and orphan pausing through `ProcessController`, retry on refusal, restore on shutdown, and a 40-event session `GuardActivityLog` with undo. |
| `RowActions.swift` | `RowActionPolicy` control rules, `ActionReport` messages, and `RowActionProgress` timers behind `HoldTimerAdapter`. |
| `WorkloadInspector.swift` | Subsystem workload classification for `inspect` and detail popovers. |
| `SupervisedTree.swift` | Throttles, pauses, resumes, and terminates a `run` command tree under one lock shared with the signal handler. |
| `Sharing.swift` | Schema v1 `SharedReadings` and compact schema v2 `CompactReport` with optional PID redaction. |
| `CLI.swift` | Subcommand dispatch, flag validation, and monotonic wait or supervision loops behind `CLIAdapter`. |

### `Sources/HeatWatch`

| File | Responsibility |
| --- | --- |
| `Theme.swift`, `Ranges.swift` | OKLCH color tokens, type scale, motion curves, SF Symbols, and `RangeBar`. |
| `MeterBar.swift` | Core Animation track, fill, and marker layers that update without redrawing the SwiftUI panel. |
| `Preferences.swift` | `UserDefaults`, `SMAppService`, and `UNUserNotificationCenter` bridges. |
| `AppActions.swift` | `NSRunningApplication`, clipboard, and Finder actions routed to `ProcessController`. |
| `Dashboard.swift`, `Explainer.swift` | Main panel, contributor lists, Settings, and detail popovers. |
| `ContributorRows.swift` | Row views for Apps, Trees, Procs, and Agents. |
| `TrendScope.swift` | 10-minute and 60-minute temperature graph. |
| `MemoryBreakdown.swift` | Memory popover with pressure strip, top five apps, Activity Monitor, and expandable swap trend. |
| `GuardActivity.swift` | Settings guard log with undo, Always allow, name exceptions, and expandable details. |
| `OverflowScroll.swift` | Configures native scroll bars with a 3-point thumb. Caps contributors at 5 of 12 rows, popovers at 520 points, and Settings at 550 points. |
| `App.swift` | `Monitor`, `StatusPanel` shortcuts and Escape layering, `AppDelegate`, and `@main HeatWatch`. |

## Safety and storage

All SMC calls are read-only, with no fan control and no privileged helper. Executable paths, bundle paths, and kernel birth times stay only in `ControlIndex`, which does not conform to `Encodable`, so the compiler blocks them from export. History stays in memory for up to 60 minutes, clears on wake or quit, and never writes to disk or sends data over the network. Read [SECURITY.md](../SECURITY.md).
