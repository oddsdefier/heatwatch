# Testing

## Automated checks

```sh
sh scripts/check.sh
```

This command runs locally and in GitHub Actions on macOS 15 (Intel) and macOS 26 (Apple silicon). The Intel job sets `SKIP_UI_CHECKS=1` because Metal aborts on that runner. Run the UI checks on a real Intel Mac when you can. The macOS 14 deployment target still requires manual checks because GitHub no longer hosts a macOS 14 runner. The suite requires Swift 6 or later, Python 3, and Apple's Command Line Tools. It downloads no test frameworks or Python packages.

| Check | Coverage |
| --- | --- |
| `sh scripts/test.sh` | Compiles `Hardware.c` and the entire `Sources/HeatWatchCore/*.swift` module under Swift 6, complete concurrency checking, and warnings as errors. Tests every deepened core module through its interface: C SMC decoding (`HardwareChecks`), status/budget/gate/projection (`ThermalAssessmentChecks`), reconnect/fanless/ps/cadence/tree/orphan (`SamplingEngineChecks`), pause/escalation/respawn/force-override (`ProcessControllerChecks`), sleep fencing/alerts/hold timers (`MonitorAndAlertsChecks`), guard retries, undo, and shutdown (`AgentGuardChecks`), row rules, messages, and timing (`RowActionsChecks`), CLI dispatch, flag errors, and `run` supervision (`CLIChecks`), and export privacy (`SharingChecks`). |
| `sh scripts/test-ui.sh` | Compiles `HeatWatchCore` and `Sources/HeatWatch/*.swift` under Swift 6, complete concurrency checking, and warnings as errors, then verifies fixed popup width and height across Apps, Trees, and Procs, empty/populated/warming states, and Celsius and Fahrenheit in light and dark appearance. |
| `sh build.sh` | Builds the release app across all three SwiftPM targets with C and Swift warnings as errors, complete concurrency checking, Info.plist lint, and ad-hoc signature verification. |
| Live diagnostic validator | Checks two live diagnostic JSON snapshots for valid optional temperature, power, memory, fan, and counter ranges, unavailable notices, and the absence of filesystem paths or kernel birth stamps. |
| `git diff --check` | Fails on patch whitespace errors. |

Tests compile directly with `swiftc` because Command Line Tools installations may lack XCTest and SwiftUI macro plugins. Assertions use `precondition`, not debug-only `assert`, so any failure exits nonzero.

Live diagnostics accept absent hardware because hosted CI Macs may expose no SMC sensors, no battery, or restricted process counters. Passing CI verifies the build and failure handling, not hardware compatibility on every Mac. The check script deletes temporary diagnostics on exit and never uploads them.

## Manual UI and CLI checks

Build and open `.build/HeatWatch.app` on a real Mac, then check each behavior:

- Verify the menu-bar temperature, Full, Compact, and Icon styles, Celsius and Fahrenheit switch, and panel guidance all agree.
- Switch between Apps, Trees, and Procs (by click and with `Cmd+1`, `Cmd+2`, `Cmd+3`) and verify the popup keeps the same width and height.
- Toggle 10m and 60m on the trend graph and click CPU, GPU, Battery, Fan, and Pressure to inspect popovers; verify Escape closes only the open popover first.
- Verify a reported 0 RPM fan shows Stopped, a fanless Mac shows Fanless, and a failed fan reading shows Unavailable.
- Run the CLI commands and verify valid JSON and exit codes:
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch budget`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch status --compact`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch gate --max-temp 90`
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch gate --max-temp invalid` (must exit with code `2`)
  - `.build/HeatWatch.app/Contents/MacOS/HeatWatch --diagnose --samples 999` (must exit with code `2`)
- Pause (`SIGSTOP`) and resume (`SIGCONT`) a disposable user CLI process such as `yes > /dev/null`, and verify Cancel is the default button on Stop and Quit dialogs.
- Sleep and wake the Mac, then verify old history and process evidence clear before fresh samples arrive.
- Copy Compact, Redacted, and Full JSON, inspect each locally, and verify that no executable paths appear and that Redacted omits PIDs.
- Check light and dark appearance and VoiceOver labels.

## Longer diagnostics

```sh
.build/HeatWatch.app/Contents/MacOS/HeatWatch --diagnose --samples 4
```

The first snapshot establishes a process baseline, and later snapshots include interval CPU usage. Samples run five seconds apart, and `--samples` requires a value from 1 to 120 (values outside that range exit with code `2`). Output includes app and process names and PIDs, so review it before sharing and never attach raw output to public issues.
