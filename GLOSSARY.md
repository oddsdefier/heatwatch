# Glossary

These terms are standard across HeatWatch code, UI, CLI, and docs.

## Telemetry

| Term | Meaning | Avoid |
| --- | --- | --- |
| `SensorReading` | One validated AppleSMC temperature in Celsius within `10..<150`. | Probe, metric, gauge |
| `Snapshot` | Export-safe point-in-time record of temperatures, power, fan, pressures, contributors, and explanation text. Holds no paths or birth times. | Reading dump, telemetry blob, payload |
| `SampleObservation` | One cycle's `Snapshot` paired with its local `ControlIndex`. | Enriched snapshot, raw snapshot |
| `HistoryPoint` | Timestamped optional CPU and GPU means held in memory for trends and slope. In memory it also keeps `ThermalPressure`, `MemoryPressure`, and swap use. Exports keep date, CPU, and GPU only. | Chart point, time-series entry |
| `ThermalPressure` | macOS thermal state: `Normal`, `Warm`, `High`, `Critical`, or `Unknown`. Separate from die temperature. | Thermal state string, heat level |
| `MemoryPressure` | macOS virtual memory pressure: `Normal`, `Warning`, `Critical`, or `Unavailable`. | RAM load, swap state |
| `MemoryStats` | Optional RAM, used swap, total swap, and compressed memory from `sysctl`. Failed reads stay absent, never zero. | RAM usage, memory score |
| `MemoryLeader` | One app tree ranked by summed physical footprint with process count and a macOS-system flag. Likely contributor, not a proven cause. | Memory hog, culprit |
| `Peak` | The hottest single CPU die sensor in the latest sample. It resets each sample and appears as Hottest core in the panel. | Max temperature, record high |
| `HeatStatus` | Overall classification: `OK`, `Warm`, `Hot`, `Warning`, `Critical`, or `Unavailable`. Elevated `ThermalPressure` overrides temperature bands. | Alert level, health status |
| `ThermalBudget` | Concurrency guidance: `full`, `reduced`, `cooldown`, `stop`, or `unknown`, with worker count and CLI exit code from `HeatStatus`, slope, battery heat, fan headroom, and `MemoryPressure`. | Throttle score, capacity grade |
| `ThermalGate` | Pass-or-wait check against a caller's temperature ceiling and `ThermalBudget`. | Thermal lock, build barrier |

## Attribution and control

| Term | Meaning | Avoid |
| --- | --- | --- |
| `Contributor` | App or tree rollup of a likely CPU and resource heat source over 30 seconds. Never a proven cause. | Culprit, heat cause, offending app |
| `AgentContributor` | Export-safe rollup of a detected AI coding agent, AI IDE, or local model and its workers, matched by executable path, bundle path, and main-thread name without command lines. | Bot entry, AI process dump |
| `ProcessReading` | One active or paused process with PID, name, parent app, interval CPU, memory, disk I/O, and sustained load time. | Task row, proc entry |
| `ProcessTree` | A process plus same-user descendants, bundle helpers, and child-led `pgid` members found from kernel `ppid` and `pgid` without command lines. | Process list, job tree |
| `OrphanedProcess` | Detached user-owned, non-system process with `ppid == 1` under sustained high CPU load for 60 seconds or more. | Zombie process, stray daemon |
| `ControlIndex` | Non-`Encodable` local metadata holding paths, bundle paths, kernel birth times, UIDs, and stopped state for icons and verified actions. | Hidden fields, UI metadata |
| `ProcessTarget` | Kernel-verified `(pid, birth)` pair that prevents PID-reuse mistakes before signaling. | PID handle, kill target |
| `ProcessScope` | Processes covered by one action: roots, descendants, and bundle helpers. | Target list, kill set |

## Operations and alerting

| Term | Meaning | Avoid |
| --- | --- | --- |
| `SamplingProfile` | Polling cadence: `Smart`, `5s`, `2s`, or `10s`, adjusted by panel visibility and `HeatStatus`. | Poll mode, refresh rate |
| `ThermalAlert` | Deduplicated notification for elevated `ThermalPressure`, 120 seconds of `Hot` CPU, or 300 seconds of an `OrphanedProcess`. | Heat warning toast, push alert |
| `AgentGuard` | Opt-in automatic guard that moves hot agents to Efficiency cores, pauses detached agent workers, and undoes its changes. | Auto-killer, watchdog |
| `RowActionPolicy` | Rule that decides whether a row can signal, throttle, or restore its processes. | Button state, row permissions |
