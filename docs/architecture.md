# Architecture

HeatWatch is a Swift Package with three targets: a small C hardware target (`Hardware`), a zero-AppKit Swift core library (`HeatWatchCore`), and a thin macOS menu-bar executable (`HeatWatch`). It links Apple system frameworks only and downloads no external packages.

See [GLOSSARY.md](../GLOSSARY.md) for canonical domain terms.

## Data flow

1. `Monitor` in `Sources/HeatWatch/App.swift` schedules samples using `MonitorCore` and `Preferences.samplingProfile`. Smart mode runs every 5 seconds while open or warm and every 10 seconds while cool and hidden.
2. `SamplingWorker` serializes calls to `SamplingEngine` in `Sources/HeatWatchCore/SamplingEngine.swift` through an actor.
3. `LiveHardwareAdapter` bridges `Sources/Hardware/Hardware.c`, `sysctl`, `ProcessInfo`, and bounded numeric `/bin/ps` behind the `HardwareAdapter` seam.
4. `SamplingEngine` handles SMC reconnects, static fan-bound caching, per-sample process identity eviction, `/bin/ps` parsing, 30-second rolling accumulation, `ppid` process-tree attribution, sustained burn tracking, orphan detection, and 60-second temperature slope. It returns a `SampleObservation` pairing an export-safe `Snapshot` with a non-`Encodable` `ControlIndex`.
5. `MonitorCore` enforces sleep/wake generation fencing, in-flight refresh coalescing, 60-minute history retention, hidden-panel render deferral, and alert rules in `ThermalAlertEngine`.
6. `Dashboard.swift` renders the panel using the `ThermalAssessment` projections for contributors, agents, and processes (which owns `macOS system` rollup and chip normalization) and delegates app/process actions through `AppActions` to `ProcessController`.
7. `HeatWatchCLI` handles `budget`, `status`, `gate`, and `--diagnose` behind a `CLIAdapter` seam without starting AppKit.

## Targets and modules

### `Sources/Hardware` (C, IOKit)

| File | Responsibility |
| --- | --- |
| `Hardware.h`, `Hardware.c` | Read-only AppleSMC protocol (8 formats + negative key cache), cached battery and power telemetry, memory pressure, CPU topology, active-core clock speed from private `libIOReport` (hidden when unavailable), `RUSAGE_INFO_V4` process metrics, user process trees (`ppid`/`pgid`), birth-verified signaling, and birth-verified `PRIO_DARWIN_BG` E-core throttling. |

### `Sources/HeatWatchCore` (Swift 6 library, zero AppKit or SwiftUI)

| File | Responsibility |
| --- | --- |
| `Models.swift` | Export-safe `Snapshot`, `Contributor`, `ProcessReading`, `SensorReading`, `HistoryPoint`, typed `ThermalPressure` and `MemoryPressure` enums, non-`Encodable` `ControlIndex` and `SampleObservation`, preference value types, and `MonotonicClock`. |
| `ThermalAssessment.swift` | Deep in-process assessment module owning `HeatStatus`, `ThermalBudget`, `GateResult`, `HeatScale`, 60-second linear temperature slope, and contributor display projection (`macOS system` rollup and normalization). |
| `AgentCatalog.swift`, `AgentAdvisor.swift` | Zero-argument AI agent classifier (`codingAgent`, `aiIDE`, `localModel`) and chip-aware optimization advisor producing worker caps and copyable guardrail snippets. |
| `SamplingEngine.swift` | Deep sampling module behind `HardwareAdapter` owning SMC reconnects, fanless caching, identity eviction, `/bin/ps` parsing, rolling 30-second accumulation, tree and agent-root attribution, orphan detection, and unified full or sensor-only `SampleObservation` assembly. |
| `ProcessController.swift` | Deep actor behind `ProcessAdapter` owning fixed-point `ProcessTree` discovery (`roots`, bundle helpers, descendants, and child-led `pgid` members), E-core background throttling/restoration by `ProcessScope`, tree pause/resume, graceful stop, multi-wave freeze-rescan-kill, and single-flight force-override cancellation. |
| `MonitorCore.swift` | Deep runtime orchestration module owning `MonitorCore`, `ThermalAlertEngine` (pressure, 120s hot, 300s orphan, 600s cooldown), and pausable `HoldTimer` behind `HoldTimerAdapter`. |
| `AgentGuard.swift` | `AgentGuard` runs the opt-in automatic guard. It decides, acts through `ProcessController`, retries refused calls, and restores speed on shutdown. `GuardActivityLog` records each automatic guard action with its trigger, outcome, and one-step undo. The log is session-only and capped at 40 events. |
| `RowActions.swift` | `RowActionPolicy` decides which controls a row offers. `ActionReport` turns each outcome into one message. `RowActionProgress` owns spinner, force, and done timing behind `HoldTimerAdapter`. |
| `WorkloadInspector.swift` | Classifies one contributor's workload by subsystem and builds the report for `inspect` and the popover. |
| `SupervisedTree.swift` | Throttles, pauses, resumes, and ends the tree of one `run` command. One lock orders the run loop and the signal handler. |
| `Sharing.swift` | Schema v1 `SharedReadings` and compact schema v2 `CompactReport` with optional PID redaction. |
| `CLI.swift` | `HeatWatchCLI` behind `CLIAdapter` with strict first-argument dispatch (`budget`, `status`, `agents`, `gate`, `run`, `--diagnose`), uniform numeric flag validation, and monotonic wait/supervision loops. |

### `Sources/HeatWatch` (thin macOS executable)

| File | Responsibility |
| --- | --- |
| `Theme.swift`, `Ranges.swift` | OKLCH theme tokens (near-black and white neutrals, one jewel hue per signal), typography scale, motion curves, SF Symbol mapping, and `RangeBar`. |
| `MeterBar.swift` | Draws each track, fill, and marker. Core Animation moves them, so a new value does not redraw the panel. |
| `Preferences.swift` | Thin `UserDefaults` + `SMAppService` adapter and `UNUserNotificationCenter` delivery adapter. |
| `AppActions.swift` | `NSRunningApplication`, clipboard, and Finder adapter. It sends tree operations to `ProcessController` and shows each `ActionReport`. |
| `Dashboard.swift`, `Explainer.swift` | Unified thermal instrument panel, contributor lists, Settings popover, and origin-aware detail popovers. |
| `ContributorRows.swift` | Row views for apps, trees, processes, and agents. |
| `TrendScope.swift` | Temperature trend graph. |
| `MemoryBreakdown.swift` | Memory popover. Up front: pressure strip, top five apps, and Activity Monitor. Behind "Details": swap trend and more apps. |
| `GuardActivity.swift` | Settings section listing guard actions, undo, "Always allow", and name-based exceptions. Rows stay compact; a click, Space, or VoiceOver press expands the full target, reason, PID, and outcome. |
| `OverflowScroll.swift` | The contributor list and popovers use a native macOS scroll bar. HeatWatch draws a 3 pt thumb and keeps the full drag target. The contributor list shows five of twelve possible rows. Popovers stop growing at 520 pt. Settings stops at 550 pt. |
| `App.swift` | Thin `Monitor` SwiftUI bridge, `StatusPanel` shortcuts and layered Escape handling, `AppDelegate`, and `@main HeatWatch`. |

## Safety and storage

All SMC calls are read-only. HeatWatch contains no fan-control command and no privileged helper. Filesystem paths, bundle paths, and kernel birth timestamps live exclusively in `ControlIndex`, which does not conform to `Encodable`, sealing them off the export seam at compile time. Monitoring stores up to 60 minutes of temperature history in memory, clears it on wake or quit, opens no sockets or network ports, and writes no snapshot files to disk. See [security and privacy](../SECURITY.md).
