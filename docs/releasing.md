# Releasing

HeatWatch releases are source archives only. `sh build.sh` applies a local ad-hoc signature, not an Apple Developer ID signature, so Gatekeeper may block separately downloaded binaries. Never tell users to disable Gatekeeper.

## Prepare

1. Bump the version and build in `Resources/Info.plist` and the fallback version in `Sources/HeatWatchCore/Sharing.swift` together.
2. Run `sh scripts/check.sh` and the manual checks in [testing.md](testing.md). Test sensors on real Mac hardware, M4 when you have one, because CI cannot prove sensor support.
3. Review the diff for private process data, credentials, machine paths, and claims of proven heat cause.
4. Confirm CI passed on the final pull request before merging to `main`. If merged files differ or you pushed directly, run CI manually on `main` and wait for a green run before tagging.

## Tag

With maintainer approval, tag the tested commit and push only that tag:

```sh
git tag -a v1.2.3 -m "HeatWatch 1.2.3" <commit>
git push origin v1.2.3
```

The [release workflow](../.github/workflows/release.yml) runs three steps:

1. It verifies the tag is on `main` and matches both version strings.
2. It runs checks on macOS 26 for Apple silicon and Intel, with native UI checks on Apple silicon. The app still targets macOS 14.
3. It creates a draft release with a source archive, `SHA256SUMS`, and a signed build attestation.

The workflow never publishes a release and never overwrites an existing one.

## Publish

1. Add compatibility limits, changes, and known issues to the draft notes.
2. Check the notes for private data.
3. Publish the draft on GitHub.

Publish only after the workflow succeeds. A cancelled job, lost runner, or failed cleanup can leave an incomplete draft. Delete that draft and rerun the job.

Rerun a job that got no runner. If checks catch a bug, fix it on `main` and cut a new version. Never move a pushed tag.

Verify a downloaded archive with GitHub CLI:

```sh
gh attestation verify heatwatch-1.2.3.tar.gz --repo oddsdefier/heatwatch
```

## Future binary releases

Downloadable binaries will require Developer ID signing, hardened runtime, notarization, and stapling. Keep signing credentials in protected repository secrets, never in source or logs. CI does not configure signing or notarization yet.
