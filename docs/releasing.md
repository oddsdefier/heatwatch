# Releasing

HeatWatch releases contain source only. `sh build.sh` creates a local ad-hoc
signed app. That is not an Apple Developer ID signature, and Gatekeeper may
block a separately downloaded build. Do not tell users to disable Gatekeeper.

## Prepare

1. Update the version/build in `Resources/Info.plist` and producer version in
   `Sources/HeatWatchCore/Sharing.swift` together.
2. Run `sh scripts/check.sh` and the manual checks in [testing](testing.md).
   Verify M4 sensor behavior on real hardware; CI cannot prove sensor
   compatibility.
3. Review the diff for private process data, credentials, machine-specific
   paths, and claims of proven heat causation.
4. Confirm that CI passes on the final pull request before merging to `main`.
   If the merged files differ or you pushed directly, run CI manually on
   `main` and wait for it to pass before tagging.

## Tag

With maintainer approval, tag the tested commit and push only that tag:

```sh
git tag -a v1.2.3 -m "HeatWatch 1.2.3" <commit>
git push origin v1.2.3
```

The [release workflow](../.github/workflows/release.yml) then:

1. Checks that the tag is on `main` and matches both version values.
2. Checks the tagged commit on macOS 26 for both Apple silicon and Intel.
   Apple silicon runs the native UI checks. The app still targets macOS 14.
3. Creates a **draft** release with a source archive, `SHA256SUMS`, and a
   signed build attestation.

The workflow never publishes a release or replaces an existing one.

## Publish

1. Edit the draft notes. Add compatibility limits, changes, and known issues.
2. Review the notes for the private data listed above.
3. Publish the draft on GitHub.

Publish only if the release workflow passed. A cancelled job, a lost runner, or
a failed cleanup can leave an incomplete draft. Delete that draft, then rerun
the job.

If a job gets no runner, rerun the failed job. If the checks find a defect, fix
it and release a new version. Do not move a pushed tag.

Users can verify a downloaded archive:

```sh
gh attestation verify heatwatch-1.2.3.tar.gz --repo oddsdefier/heatwatch
```

## Future app downloads

A future downloadable app release should use Developer ID signing, hardened
runtime, notarization, and stapling before distribution. Credentials belong in
protected repository secrets, never in source or build logs. Signing and
notarization are not set up by this repository's CI.
