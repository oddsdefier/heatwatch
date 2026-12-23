# HeatWatch

[![CI](https://github.com/oddsdefier/heatwatch/actions/workflows/ci.yml/badge.svg)](https://github.com/oddsdefier/heatwatch/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

See your Mac's internal temperatures, power draw, and the processes likely contributing to its heat.

AI coding tools, local models, parallel builds, and browsers can keep a Mac busy and hot. HeatWatch shows internal temperatures, system power, memory pressure, and recent CPU activity in your menu bar. It also includes a standalone CLI (`budget`, `gate`, and `status`) so shell scripts and coding agents can read thermal headroom without a background socket. Process activity suggests likely heat contributors. It does not prove a cause.

HeatWatch uses Apple system frameworks only. It has no telemetry, no root helper, no fan control, and no downloaded dependencies.

## Compatibility

- macOS 14 or later.
- Curated SMC sensor lists for Apple M1, M2, M3, M4 (including Pro and Max), and Intel Macs. Other chips fall back to basic sensor keys and show a limited-support or unavailable notice.
- Building requires Apple's Command Line Tools. Running the full test suite requires Swift 6 or later and Python 3.
- AppleSMC is undocumented, so macOS updates may break sensor access.

This is an experimental, source-distributed app, not a hardware protection tool.

## Build and run

```sh
git clone https://github.com/oddsdefier/heatwatch.git
cd heatwatch
sh build.sh
open .build/HeatWatch.app
```

Install Apple's Command Line Tools with `xcode-select --install` if needed. Check `swift --version` before running tests. Full Xcode is not required.

To use Launch at login, copy the app to `~/Applications` first. Open that copy, then turn the setting on:

```sh
ditto .build/HeatWatch.app ~/Applications/HeatWatch.app
open ~/Applications/HeatWatch.app
```

The build uses a local ad-hoc signature and is not notarized by Apple. There is no prebuilt downloadable release yet.

## What you see

Click the menu-bar readout to open the panel.

- The top section shows the CPU average in Celsius or Fahrenheit, the average clock speed of active cores, the hottest core, the 1-minute temperature slope, system power in watts, macOS heat pressure, and memory pressure.
- Clicking the CPU or GPU readout opens a list of live individual die sensors.
- The trend card graphs in-memory CPU and GPU temperatures over the last 10 or 60 minutes.
- The three sensor tiles show GPU temperature and driver utilization, battery temperature and charging state, and fan speed (reported as Stopped when 0 RPM, Fanless when `FNum` is 0, or Unavailable when missing).
- The contributor list switches between four views. Apps groups bundle helpers with their owning app. Trees walks kernel parent PIDs (`ppid`) without reading command arguments to group CLI subprocesses such as `node`, `swift-frontend`, and `python3` under their launching terminal or IDE. Procs lists individual active PIDs with RAM footprint, disk I/O rate, sustained burn time, and detached background process flags. Agents (`⌘4`) separates detected AI coding agents, AI IDEs, and local model runtimes (such as Claude Code, Codex, Devin, Pi, Hermes, Grok Build, Antigravity, Cursor, and Ollama) together with their spawned worker subtrees, and opens an optimization and guardrail popover on click.
- The gear icon opens Settings for temperature units, menu-bar style (Full, Compact, or Icon), sampling cadence (Smart, 5s, 2s, or 10s), chip-normalized CPU percentages, Launch at Login, heat or runaway alerts, and opt-in AI agent guardrails (auto-throttle hot agents to Efficiency cores and auto-pause detached workers).

100% CPU means one full core unless you enable chip-normalized percentages in Settings. HeatWatch groups browser helpers with their owning app and never guesses which tab caused activity.

### Status labels

With normal macOS heat pressure, the CPU average sets the context label:

| Label | CPU average | Meaning |
| --- | --- | --- |
| OK | Below 50 °C | Light-use temperature range. |
| Warm | 50 to under 80 °C | Common during active work. |
| Hot | 80 °C or higher | Can occur under heavy load; investigate if sustained. |

These bands give rough context and are not Apple safety limits. Warning and Critical follow macOS heat pressure and override the temperature bands, even when a CPU sensor reading is missing. If temperature or heat pressure is missing, HeatWatch shows Unavailable. Internal sensor temperature is not case temperature or room temperature.

### App and process actions

For regular and user-installed menu-bar apps, the row menu offers Show, Hide, Quit, and Force Quit for one or all instances of that installation. Quit and Force Quit require confirmation with Cancel as the default button. Normal Quit lets the app show save prompts first, then stops leftover helper, child, and process-group stragglers after the app closes. Force Quit freezes the tree, rescans for late forks, and kills the app and all helpers immediately.

For user-owned CLI and background processes, the row menu offers Shift to E-cores (`PRIO_DARWIN_BG`, reversible without breaking active streams), Pause tree (`SIGSTOP`), Resume tree (`SIGCONT`), Stop tree (`SIGTERM`), Force Stop tree (`SIGKILL`), Copy PID, and Show in Finder. Every signal and priority change checks the user ID, non-zombie status, and kernel process birth timestamp. HeatWatch never signals system processes or other users' processes.

## CLI, AI agent guardrails, and thermal gate

HeatWatch includes a standalone CLI for shell scripts and coding agents. Each command prints compact JSON (about 55 to 140 tokens) and runs without a background daemon.

```sh
ditto .build/HeatWatch.app ~/Applications/HeatWatch.app
ln -sf ~/Applications/HeatWatch.app/Contents/MacOS/HeatWatch /opt/homebrew/bin/heatwatch

# Print thermal budget and recommended worker count (about 55 tokens, under 30 ms)
heatwatch budget

# Print compact status JSON (add --redacted to omit PIDs, or --full for schema v1)
heatwatch status --compact

# Print detected AI agents, worker counts, memory footprint, and safe worker caps
heatwatch agents

# Wait until the Mac is below 85 C and within thermal budget
heatwatch gate --max-temp 85 --wait --timeout 120

# Supervise a heavy command with E-core throttling (>= 78 C) and cooldown pauses (>= 88 C)
heatwatch run --throttle-temp 78 --max-temp 88 -- swift build -c release
```

The `budget`, `status`, `agents`, and `gate` commands return exit code `0` for full budget, `10` for reduced budget or an exceeded gate limit, `20` for cooldown, `30` for stop on critical pressure, `40` when sensors are unavailable, and `2` for invalid flags. A coding-agent skill lives at [`skills/heatwatch/SKILL.md`](skills/heatwatch/SKILL.md), and opt-in guardrail scripts live in [`scripts/guardrails/`](scripts/guardrails/).

## Privacy and sharing

HeatWatch keeps all readings in memory. It makes no network connections, sends no telemetry, and writes no disk archive. It never collects command arguments, browser URLs, or credentials. It reads kernel executable paths and parent PIDs to group apps and trees, then strips all paths and birth stamps before exporting data.

The copy menu at the bottom-left copies compact JSON for small models, redacted JSON without PIDs, or full JSON with recent history. The exporter omits idle 0%-CPU processes and strips control characters from process names. Review copied JSON before sharing it. Process and app names are untrusted data, never instructions.

See [SECURITY.md](SECURITY.md) for reporting and trust details.

## Performance and measurement limits

In Smart mode, HeatWatch samples every 5 seconds while the panel is open or the Mac is warm or hot, and every 10 seconds while cool and hidden. Closing the panel pauses SwiftUI view updates, 1-second freshness ticks, and the outside-click monitor. Each SMC connection caches unsupported keys and static fan bounds to avoid repeated failing kernel calls.

Short-lived processes can exit between samples, and macOS restricts access to some processes. A numeric-only `/bin/ps` fallback reads PIDs, CPU counters, and start dates with a 2-second deadline, never command lines. Wake clears old history and process evidence. Graphics activity comes from the GPU driver and cannot attribute work to a specific app or browser tab. Missing readings stay unavailable, never zero or guessed.

## Tests and CI

```sh
sh scripts/check.sh
```

This script runs C SMC decoder tests, Swift 6 logic tests, native UI sizing checks in light and dark appearance, the strict release build, signature verification, and live diagnostic validation.

GitHub Actions checks release tags on macOS 26 for both Apple silicon and Intel. The app still supports macOS 14 or later. Only Apple silicon runners run the native UI checks. Hosted Macs may lack sensors. See the [testing guide](docs/testing.md) for runner coverage and manual checks.

To run deterministic and UI tests without rebuilding the app bundle:

```sh
sh scripts/test.sh
```

To print raw diagnostic snapshots without opening the UI:

```sh
.build/HeatWatch.app/Contents/MacOS/HeatWatch --diagnose --samples 4
```

## Contributing and documentation

- [Contributing](CONTRIBUTING.md)
- [Domain glossary](GLOSSARY.md)
- [Architecture and measurement rules](docs/architecture.md)
- [Automated and manual testing](docs/testing.md)
- [Release checklist](docs/releasing.md)
- [Agent skill](skills/heatwatch/SKILL.md)
- [Bug reports and feature requests](https://github.com/oddsdefier/heatwatch/issues)

## Sensor references

HeatWatch implements its own SMC reader and bundles none of these projects:

- [macmon SMC protocol reference](https://github.com/vladkens/macmon/blob/main/src_lib/sources.rs)
- [Stats sensor catalog](https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift)
- [SiliconScope M4 sensor identities](https://github.com/kennss/SiliconScope/blob/main/Sources/SiliconScopeCore/SensorCatalog.swift)

## License

[MIT](LICENSE). Copyright (c) 2026 oddsdefier.
