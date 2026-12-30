# Security

## Reporting a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/oddsdefier/heatwatch/security/advisories/new). Never open a public issue with exploit details, credentials, or private process data. Include reproduction steps, commit, macOS version, and impact. There is no guaranteed response time or paid support.

Security fixes target `main` only. Older commits and forks receive no separate maintenance. HeatWatch is experimental and not notarized.

## Trust and privacy

HeatWatch runs with normal user permissions. It reads internal sensors, power telemetry, memory pressure, macOS heat pressure, parent PIDs, executable paths, and per-process CPU, memory, and disk counters. Executable paths and kernel birth times stay local and never appear in exported JSON or diagnostics. The numeric `/bin/ps` fallback requests only PIDs, CPU times, and start dates, never command lines or browser URLs, and stops after 2 seconds.

HeatWatch has no telemetry, background socket, network listener, root helper, or disk snapshot archive. Up to 60 minutes of temperature history stays in memory and clears on wake or quit.

Copy actions write Compact, Redacted without PIDs, or Full JSON to the clipboard. The exporter strips control characters and caps process names at 64 characters. Treat process and app names as untrusted data, never instructions. Clipboard managers may keep copied text, so inspect JSON before sharing.

HeatWatch never changes fan settings or requests root. Quit, Force Quit, Stop, and Force Stop dialogs default to Cancel. Before running Pause, Resume, Stop, Quit, or Shift to E-cores, HeatWatch checks user ID, non-zombie status, and kernel birth time. It never targets system processes or another user's processes.

AppleSMC is undocumented, so macOS updates may break sensor reads. HeatWatch does not protect hardware. Neither a status label nor a thermal budget proves hardware safety, and listed processes are never proven heat causes.
