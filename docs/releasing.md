# Releasing

Releases are cut from `main` by pushing an approved stable tag (`vX.Y.Z`); `.github/workflows/release.yml` does the building, signing,
notarizing and publishing, and the Tauri update feed in `updates/` follows. The version number and the go-ahead are always the owner's.

## Checklist

1. Write the notes: `script/preflight_release.py X.Y.Z --draft` prints the commit subjects since the last release as a starting point.
   Save the plain-language version as `release/X.Y.Z.md` (the workflow refuses empty notes) and commit it to `main`.
2. Run `script/preflight_release.py X.Y.Z` before tagging. It verifies release metadata and generated translations, then runs the
   UI unit tests, desktop checks, release-script tests and UI test inventory in parallel. For full local UI regression, install Chromium
   and WebKit and add `--tests --ui-workers 3`. Use `--metadata-only` to inspect release metadata.
3. When the preflight says it is ready to start the cloud release, push the approved tag:
   `git tag vX.Y.Z && git push origin vX.Y.Z`.
4. Watch the workflow through publication and verify the public updater feed. The release waits for signed packages, all required
   regression results and the Ubuntu installation tests. The preflight command never pushes a tag.

## Recovering a release run

- Use `gh run rerun RUN_ID --failed` to retry failed jobs in the same run. Playwright retries an individual failing case once first
  and keeps its initial failure in the test report.
- When a workflow fix requires a new run, reuse previously successful signed builds for the same approved tag with
  `gh workflow run release.yml --ref main -f tag=vX.Y.Z -f packages_run_id=RUN_ID`.
  Use a completed release run with all three successful package jobs and their package manifests still available. Release package artifacts
  are retained for seven days. The workflow checks the source run, tag commit, version and file hashes, and runs the required tests
  before publishing. Runs created before package manifests were added require a new build.

## What is not released any more

The native macOS app (1.0.12 "classic") is frozen: its installer stays downloadable and nothing new is built from it. Updates, fixes and
features ship only in the 2.x Tauri line. Windows and Linux in-app updates use Tauri's updater (AppImage on Linux); the DEB package and the
NSIS installer are for first installs, see `docs/desktop-clients.md#installers`.

## Build time and cache reuse

- Every main commit runs the full CI suite, including documentation commits; queued main commits do not replace one another.
  New PR commits cancel superseded runs. Documentation-only PRs skip expensive jobs but still finish the `CI` gate successfully;
  require that stable check in branch protection rather than matrix job names. Empty, oversized or mixed code/documentation diffs run
  the full suite. Failure or cancellation of an expected suite fails the gate, never turns it into a successful documentation skip.
- Main CI runs the same UI and Swift regression checks as releases, without signing or packaging. A release can wait for its matching
  `main` push CI while building the signed packages. The release requires the same source commit and matching test workflows, and
  verifies that all 12 UI shards, Swift tests and the final CI gate succeeded. If there is no eligible run, the release runs those checks itself.
  Main CI prepares separate Rust dependency,
  Swift build and NuGet caches on `main`, where future release tags can restore them. Tag-only caches cannot be reused by another tag
  ([GitHub cache scope](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#restrictions-for-accessing-a-cache)).
  The same rule covers release builds: each tag run restores a release-profile Rust cache and a prebuilt Swift helper, and the
  `Warm release build cache` workflow rebuilds `main` after a successful publication to refresh both for the next tag. That release
  compile is the dominant packaging cost, so a warm cache removes most of it; the first release after a dependency change still
  compiles from scratch.
  Node and NuGet use setup-action caches. Rust uses `rust-cache` to retain compatible dependencies and discard workspace binaries and
  incremental intermediates. Its key follows the OS, architecture, compiler and dependency locks, not each source commit. Swift keys
  follow Xcode/Swift, dependency locks and actual Swift package inputs, not unrelated web or documentation commits. Swift is saved before
  signing. Restoring a cache never skips tests. Installers, signing credentials and update manifests are not cached.
  Avoid per-commit multi-gigabyte caches and browser caches: their upload/restore costs and eviction pressure can outweigh downloading.
- UI regression and native building/packaging run in separate jobs. Publishing still waits for both jobs on all three systems.
  Ubuntu 22.04 and 24.04 install checks start as soon as the Linux package is available.
  Swift backend tests also run independently of Mac helper/shell building; neither cache hits nor a successful build skip those tests.
  The test job only reads the Swift cache, so it cannot race the helper job to save a partial cache. Swift still recompiles substantial
  code after restoring `.build`; treat this as partial reuse, not a guarantee of a no-op build.
  Each OS runs four UI shards of individual isolated cases, serial within each shard; large files cannot monopolize a runner.
  Frontend unit/script checks still run once on each actual OS, not once per shard;
  platform-independent migration metadata and CI policy checks run once on Ubuntu. Failed UI checks block publication even if an installer
  has already been built. Windows downloads only Chromium's precompiled headless shell, without DISM media-feature installation;
  Linux WebKit keeps its system dependencies. Each UI artifact includes a JSON report with case outcomes and durations for future balancing.
- `playwright.release.config.ts` collects every existing test once per platform: WebKit on macOS/Linux, Chromium on Windows.
  Shared regression and compact layout suites are disjoint and retain their respective viewport/motion settings. The original standalone
  Chromium/WebKit and preview commands remain available for targeted diagnosis; releases no longer run all three overlapping suites.
  `script/ci/check_ui_coverage.py` compares their inventories and fails if any case is missing or duplicated.
- Local preflight checks validate simulated platform behavior; Windows/Linux native webviews, helpers and packaging are checked on their
  cloud runners. Signatures, macOS notarization, signed helper startup and Ubuntu package migration checks remain required.
- The first run is a cold cache baseline. Compare later warm-cache runs of the same workflow before claiming a speedup. Browser system
  dependencies remain installed on Linux. Use `python3 script/ci/actions_timing.py --output /tmp/actions-timing` to export the latest 50
  runs and per-job queue, preparation, test, build and cache timings using `gh`. Failed/cancelled runs are retained separately; combined
  build/test steps in historical workflows cannot be separated from timestamps alone. New shell builds and tests have separate steps.

## Linux compatibility and repair builds

Linux packages are built on Ubuntu 22.04 (glibc 2.35). Packaging rejects newer glibc requirements in the shell, bundled helper and shared libraries. Production packages must pass installation/migration and graphical startup checks on both Ubuntu 22.04 and 24.04; the same DEB and AppImage are tested on both systems, with empty user profiles.

The Tauri migration workflow supports `platforms: linux` for Linux-only signed verification artifacts, without rebuilding macOS/Windows or publishing a release. Existing published binaries remain immutable. A same-app-version Linux repair can be added under new asset names (for example `linux1`) with a Debian package revision (`2.3.5-1`), a separate checksum manifest and matching AppImage signature. Existing 2.3.5 installations will not automatically discover an equal-version repair: manual download/reinstallation is required unless a new app version is published. Do not overwrite the original release assets or silently repoint their signatures.
