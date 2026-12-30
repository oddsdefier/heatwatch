# Testing

## Automated checks

```sh
sh scripts/check.sh
```

This command builds the release app once. Both test suites link the same static `HeatWatchCore` library, which includes `Hardware`. Standalone test commands build only the library and the requested checks.

| GitHub Actions run | Apple silicon | Intel |
| --- | --- | --- |
| Pull request | macOS 15 | macOS 15 |
| Manual branch run | macOS 26 | macOS 15 |
| Release tag or manual tag run | macOS 26 | macOS 26 |

CI tests the proposed merge on each pull request. A push to `main` starts no new build. After a direct push, or if the merged files differ from the tested files, select **Actions → CI → Run workflow** on `main`.

Hosted Intel jobs set `SKIP_UI_CHECKS=1` because of Metal rendering failures. Run the UI checks on a real Intel Mac when you can. Check macOS 14 support manually. The suite requires Swift 6 or later, Python 3, and Apple's Command Line Tools. It downloads no test frameworks or Python packages.

| Check | Coverage |
| --- | --- |
| `sh scripts/test.sh` | Runs core checks and then UI checks. Core checks cover C SMC decoding (`HardwareChecks`), status/budget/gate/projection (`ThermalAssessmentChecks`), reconnect/fanless/ps/cadence/tree/orphan (`SamplingEngineChecks`), pause/escalation/respawn/force-override (`ProcessControllerChecks`), sleep fencing/alerts/hold timers (`MonitorAndAlertsChecks`), guard retries, undo, and shutdown (`AgentGuardChecks`), row rules, messages, and timing (`RowActionsChecks`), CLI dispatch, flag errors, and `run` supervision (`CLIChecks`), and export privacy (`SharingChecks`). |
| `sh scripts/test-ui.sh` | Runs only the UI checks. Verifies fixed popup width and height across Apps, Trees, and Procs, empty/populated/warming states, and Celsius and Fahrenheit in light and dark appearance. |
| `sh build.sh` | Builds the release app across all three SwiftPM targets with C and Swift warnings as errors, complete concurrency checking, Info.plist lint, and ad-hoc signature verification. |
| Live diagnostic validator | Checks two live diagnostic JSON snapshots for valid optional temperature, power, memory, fan, and counter ranges, unavailable notices, and the absence of filesystem paths or kernel birth stamps. |
| `git diff --check` | Fails on patch whitespace errors. |

The test scripts use `swiftc` with Swift 6, complete concurrency checks, and warnings as errors because Command Line Tools installations may lack XCTest and SwiftUI macro plugins. Assertions use `precondition`, not debug-only `assert`, so any failure exits nonzero.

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
