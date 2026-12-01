# TokenPlan macOS TestFlight

The current desktop app uses the `TokenPlanDesktop` scheme in
`platforms/macos-store/TokenPlanStore.xcodeproj`. The `TokenPlan` scheme builds
the original native app and does not include the current Google account setup.

The Tauri scheme packages the web interface, Rust executable, sandboxed Swift
helper and their licenses. It uses the existing App Store Connect app
`6821419145` (`com.onevalar.tokenplan`). TestFlight handles updates for this
build. The regular desktop release remains a separate distribution.

The `TokenPlan Tauri TestFlight` workflow (`1698bcaa-0bb2-4c8b-bb3b-3ac495466029`)
is configured for manual, clean builds from `main`, with required macOS Test
and App Store-eligible Release Archive actions. Use
`TestFlight/WhatToTest.zh-Hans.txt` for Chinese build notes and verify the build
number, source SHA, `TokenPlan Internal` and `testusers` groups, Beta App Review
status and automatic notification before reporting availability. The groups are
`23b2110e-0d1b-448d-861a-be8c0413f8a5` and
`6b33bd99-10f0-422a-a1e9-c13ad56bc8e8`, respectively.

After changing the scheme or file layout, regenerate and commit the project
with `xcodegen generate --spec platforms/macos-store/project.yml`.

## 2.3.6 (6), December 1, 2026

- Xcode Cloud run `9cc278f0-0c85-4b35-ab61-e3d3288ec725` built
  `4bf15ef053061a290381935356b4f55537a43d45`. The four Antigravity tests, five
  Store tests and Release Archive passed. Apple processed the build as valid.
- App Store Connect build `dd80a6c2-f3ea-47eb-8c20-033307d03112` has Chinese and
  English What to Test notes. The existing reviewer contact is on file.
- This build was assigned to both existing groups through the ASC CLI after
  the cloud archive. The internal group is testing and the external group is
  waiting for Beta App Review. Automatic notification is enabled for this build.
  Workflow-level group assignment has yet to be configured.
