# HeatWatch

A standalone macOS thermal monitor that reads internal hardware temperatures, power draw, memory pressure, and process CPU activity to surface likely heat contributors without root access or fan control.

## Language

### Telemetry

**SensorReading**:
A single validated internal temperature measurement from an AppleSMC key, expressed in Celsius within the physical range `10..<150`.
_Avoid_: Probe, metric, gauge

**Snapshot**:
An immutable, export-safe point-in-time record of hardware temperatures, power draw, fan speed, memory pressure, thermal pressure, active contributors, and explanation text. Contains no filesystem paths or kernel birth timestamps.
_Avoid_: Reading dump, telemetry blob, payload

**SampleObservation**:
A paired `Snapshot` and `ControlIndex` produced by one sampling cycle, keeping export-safe telemetry separate from local process-control metadata.
_Avoid_: Enriched snapshot, raw snapshot

**HistoryPoint**:
One timestamped pair of optional CPU and GPU mean temperatures held in memory for recent trend graphing and slope calculation. In memory it also keeps `ThermalPressure`, `MemoryPressure`, and swap use, so likely contributors link to heat and memory events. Export keeps only date, CPU, and GPU.
_Avoid_: Chart point, time-series entry

**ThermalPressure**:
macOS's authoritative thermal state (`Normal`, `Warm`, `High`, `Critical`, or `Unknown`), reported by the operating system and distinct from raw die temperature.
_Avoid_: Thermal state string, heat level

**MemoryPressure**:
macOS's virtual memory pressure level (`Normal`, `Warning`, `Critical`, or `Unavailable`), reflecting memory and swap stress alongside thermal load.
_Avoid_: RAM load, swap state

**MemoryStats**:
Optional physical RAM, swap used, swap total, and compressed memory sizes read through `sysctl`. A failed read stays absent, never zero.
_Avoid_: RAM usage, memory score

**MemoryLeader**:
One app tree ranked by summed physical footprint, idle or active, with process count and a macOS-system flag. A large group is a likely contributor, not a proven cause.
_Avoid_: Memory hog, culprit

**Peak**:
The hottest single CPU die sensor in the latest sample. It resets each sample. It is not a session or history maximum. The panel labels it "Hottest core".
_Avoid_: Max temperature, record high

**HeatStatus**:
The overall menu-bar and panel classification (`OK`, `Warm`, `Hot`, `Warning`, `Critical`, or `Unavailable`), where elevated `ThermalPressure` overrides temperature bands.
_Avoid_: Alert level, health status

**ThermalBudget**:
A deterministic concurrency recommendation (`full`, `reduced`, `cooldown`, `stop`, or `unknown`) with suggested worker count and CLI exit code derived from `HeatStatus`, temperature slope, charging battery heat, fan headroom, and `MemoryPressure`.
_Avoid_: Throttle score, capacity grade

**ThermalGate**:
A pass-or-wait decision evaluating whether current hardware conditions stay within a caller's temperature ceiling and `ThermalBudget`.
_Avoid_: Thermal lock, build barrier

### Attribution and control

**Contributor**:
An app or process-tree rollup representing a likely CPU and resource heat source over the rolling 30-second window. Always an inferred contributor, never a proven cause.
_Avoid_: Culprit, heat cause, offending app

**AgentContributor**:
An export-safe rollup of a detected AI coding agent, AI IDE, or local model runtime plus its spawned descendant worker tree, classified solely from executable paths, bundle paths, and main-thread names without inspecting command lines.
_Avoid_: Bot entry, AI process dump

**ProcessReading**:
A single active or paused process entry carrying its PID, display name, owning app, interval CPU percentage, memory footprint, disk I/O rate, and sustained burn duration.
_Avoid_: Task row, proc entry

**ProcessTree**:
A process plus all same-user descendants, bundle-owned helpers, and child-led process-group members discovered via kernel parent PIDs and process-group IDs without reading command lines.
_Avoid_: Process list, job tree

**OrphanedProcess**:
A detached (`ppid == 1`), user-owned, non-system CLI or background process sustaining high CPU usage for at least 60 seconds after its parent exited.
_Avoid_: Zombie process, stray daemon

**ControlIndex**:
Non-exportable local metadata (executable paths, `.app` bundle paths, kernel birth timestamps, UID ownership, and stopped state) used exclusively for UI icons and verified process actions.
_Avoid_: Hidden fields, UI metadata

**ProcessTarget**:
A kernel-verified `(pid, birth)` identity pair preventing PID-reuse mistakes when signaling a process.
_Avoid_: PID handle, kill target

**ProcessScope**:
The set of processes that one action covers: the root processes, their descendants, and any bundle helpers.
_Avoid_: Target list, kill set

### Operations and alerting

**SamplingProfile**:
The user-selected polling cadence (`Smart`, `5s`, `2s`, or `10s`) governing how frequently hardware and processes are sampled based on panel visibility and `HeatStatus`.
_Avoid_: Poll mode, refresh rate

**ThermalAlert**:
A deduplicated user notification triggered by elevated `ThermalPressure`, sustained `Hot` CPU temperature (120 seconds or more), or a long-running `OrphanedProcess` (300 seconds or more).
_Avoid_: Heat warning toast, push alert

**AgentGuard**:
The opt-in automatic guard. It moves hot agents to Efficiency cores, pauses detached agent workers, and undoes its own changes.
_Avoid_: Auto-killer, watchdog

**RowActionPolicy**:
The rule that decides if a row can signal, throttle, or restore its processes.
_Avoid_: Button state, row permissions
