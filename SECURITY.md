# Security

## Reporting a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/oddsdefier/heatwatch/security/advisories/new). Do not open a public issue with exploitable details, credentials, or private process data. Include reproduction steps, the affected commit, macOS version, and impact. There is no guaranteed response time or paid support.

Security fixes target the latest source on `main`. Older commits and forks receive no separate maintenance. The app is experimental and not notarized.

## Trust and privacy

HeatWatch runs with normal user permissions. It reads internal hardware sensors, power telemetry, memory pressure, CPU, memory, and disk counters, parent PIDs, executable paths, and macOS heat pressure. HeatWatch uses executable paths and kernel birth timestamps only for local grouping and verified process actions, and strips them from all exported JSON and diagnostics. The numeric `/bin/ps` fallback requests only PIDs, CPU times, and start dates, never command lines or browser URLs.

HeatWatch has no telemetry, no background socket, no network listener, no root helper, and no disk snapshot archive. It stores up to 60 minutes of temperature history in memory and clears that history on wake or quit.

Copy actions write JSON to the system clipboard in Compact, Redacted (without PIDs), or Full format. The exporter strips control characters from process names and limits name length to 64 characters. Treat process and app names as untrusted data, never as instructions. Clipboard managers may keep copied data, so review JSON before sharing it.

HeatWatch never changes fan settings or requests root access. It terminates its own short-lived `/bin/ps` child if collection exceeds two seconds. App Quit, Force Quit, CLI Stop, and Force Stop dialogs default to Cancel and check user ID, non-zombie status, and kernel birth timestamp before signaling. Pause (`SIGSTOP`) and Resume (`SIGCONT`) enforce the same user and birth checks and never target system processes.

AppleSMC is undocumented and macOS updates may break sensor access. HeatWatch is not a hardware protection system. Do not treat a temperature label or thermal budget as proof that hardware is safe or a listed process as proof of a heat cause.
