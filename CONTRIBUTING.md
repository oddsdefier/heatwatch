# Contributing

We welcome bug reports, doc fixes, and hardware compatibility reports.

## Setup

You need macOS 14 or later, Apple's Command Line Tools, Swift 6 or later, and Python 3. Run `xcode-select --install` if needed and verify `swift --version`. HeatWatch has no third-party packages.

```sh
git clone https://github.com/oddsdefier/heatwatch.git
cd heatwatch
git config core.hooksPath .githooks
sh scripts/check.sh
open .build/HeatWatch.app
```

Use `sh scripts/test.sh` or `sh build.sh` for faster local loops. Read [docs/architecture.md](docs/architecture.md) and [docs/testing.md](docs/testing.md) for layout and test details.

## Rules for changes

- Use Apple system frameworks only. Discuss any external dependency first.
- Keep hardware access read-only. Never request root or touch fan settings.
- Keep missing temperatures as Unavailable, never zero or guessed values.
- Drive warnings from macOS heat pressure. Keep temperature bands as context only.
- Describe processes as likely contributors, never proven heat causes.
- Never collect command arguments, browser URLs, or credentials.
- Never add telemetry, a background server, or disk snapshot archives.
- Keep Quit normal, confirmed, and cancellable with Cancel as the default button.
- Keep Force Quit separate and confirmed, never automatic.
- Add tests for calculation or privacy changes and update matching docs.

## Reporting bugs

Use the bug report template and include your chip, macOS version, commit or version, and reproduction steps. Built-in sensor lists cover Apple M1 through M4 and Intel Macs. Reports from other Macs help us add keys, without a promise of support.

Review and redact screenshots or copied JSON before posting. Never attach credentials or unreviewed process logs. Follow [SECURITY.md](SECURITY.md) to report a vulnerability privately.

## Commits

Use [Conventional Commits](https://www.conventionalcommits.org/) with a lowercase subject:

```text
fix(sensors): show unavailable when a read fails
```

- Types are `feat`, `fix`, `docs`, `style`, `refactor`, `test`, `chore`, `ci`, `build`, and `perf`.
- The scope is optional. Limit subjects to 72 characters with no trailing period.
- Leave line 2 blank and explain why in the body when needed.
- Never add AI or tool credit lines.

Setting `core.hooksPath` to `.githooks` checks messages locally and runs `gitleaks` when installed. It overrides any global `core.hooksPath` for this clone.

## Pull requests

Format pull request titles like commit subjects, keep bodies short, and fill in `Summary`, `Validation`, and `Risks`. CI enforces title, body, and commit rules.

Keep each pull request focused on one change. Sensor changes must cite a key reference and show real-hardware results, with unavailable cases tested too. Never run synthetic load or request root just to validate a patch.

Contributions use the [MIT license](LICENSE). Discuss the code, not the person, and never post someone else's private data.
