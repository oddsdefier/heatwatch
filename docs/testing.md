# Testing

## Automated checks

```sh
sh scripts/check.sh
```

`sh scripts/check.sh` builds the release app once, links both test binaries against static `HeatWatchCore`, runs all checks, validates two live diagnostic snapshots, and checks patch whitespace. Standalone test commands build only `HeatWatchCore` and the requested suite.

| GitHub Actions run | Apple silicon | Intel |
| --- | --- | --- |
| Pull request | macOS 15 | macOS 15 |
| Manual branch run | macOS 26 | macOS 15 |
| Release tag or manual tag run | macOS 26 | macOS 26 |

CI tests each pull request's proposed merge. Pushes to `main` start no build. After a direct push, or if merged files differ from the tested pull request, open the Actions tab, select CI, and choose Run workflow on `main`.

Hosted Intel runners set `SKIP_UI_CHECKS=1` because Metal aborts on UI rendering there. Run UI checks on a real Intel Mac when you can, and check macOS 14 manually. The suite needs Swift 6 or later, Python 3, and Command Line Tools, with no downloaded packages.

| Check | Coverage |
| --- | --- |
| `sh scripts/test.sh` | Runs all 11 core suites in `Tests/` and then the UI suite. Covers SMC decoding, thermal assessment, sampling and `/bin/ps`, process trees and signaling, wake fencing and alerts, agent detection and guardrails, workload inspection, row actions, CLI supervision, and export privacy. |
| `sh scripts/test-ui.sh` | Runs `Tests/UI/Checks.swift`. Checks the fixed 416-point width and constant height across all four views, Celsius and Fahrenheit, and empty, populated, warming, and unavailable states. Also checks meter bars, popover overflow, UI state helpers, and light and dark appearance. |
| `sh build.sh` | Release build across all three targets with C and Swift warnings as errors, complete concurrency checks, `Info.plist` lint, and ad-hoc signature verification. |
| `scripts/check-diagnostics.py` | Validates two live diagnostic JSON snapshots for valid ranges, unavailable notices, and zero paths or kernel birth times. |
| `git diff --check` | Fails on patch whitespace errors. |

Test scripts invoke `swiftc` directly with Swift 6, complete concurrency checks, and warnings as errors because Command Line Tools may lack XCTest and SwiftUI macro plugins. Assertions use `precondition`, not debug-only `assert`, so every failure exits nonzero.

Hosted CI Macs often expose no SMC sensors or battery. A green CI run proves the code builds and handles missing data cleanly, not that sensors work on every Mac. `check.sh` writes diagnostics to a temporary file and removes it on exit.

## Manual checks

Build and open `.build/HeatWatch.app` on a real Mac, then check each item:

- Menu-bar temperature, Full, Compact, and Icon styles, unit toggle, and panel guidance agree.
- Switching across `Apps`, `Trees`, `Procs`, and `Agents` by click and `Cmd+1` through `Cmd+4` keeps panel size fixed.
- Toggling `10m` and `60m` updates the graph. Clicking tiles opens popovers, and Escape closes the popover before the panel.
- A 0 RPM fan shows Stopped, a fanless Mac shows Fanless, and a failed read shows Unavailable.
- CLI commands return valid JSON and expected exit codes:
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch budget`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch status --compact`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch agents`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch inspect Finder --redacted`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch gate --max-temp 90`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch gate --max-temp invalid` exits `2`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch --diagnose --samples 999` exits `2`
- Pausing with `SIGSTOP` and resuming with `SIGCONT` works on a disposable command like `yes > /dev/null`, and Stop or Quit dialogs default to Cancel.
- Sleep and wake clear old history and process evidence before new samples arrive.
- Compact, Redacted, and Full JSON contain no paths, and Redacted omits PIDs.
- Light appearance, dark appearance, and VoiceOver labels read cleanly.

## Longer diagnostics

```sh
.build/HeatWatch.app/Contents/MacOS/HeatWatch --diagnose --samples 4
```

The first sample sets a process baseline. Later samples include interval CPU. Samples run 5 seconds apart, and `--samples` accepts 1 to 120 or exits `2`. Output includes app names, process names, and PIDs, so inspect it locally and never attach raw output to public issues.
