#!/bin/bash
set -euo pipefail
if [[ "${CI_XCODEBUILD_ACTION:-}" == test || "${CI_XCODEBUILD_ACTION:-}" == build-for-testing ]]; then
    cd "${CI_PRIMARY_REPOSITORY_PATH:?}"
    swift test --filter AntigravityMultiAccountTests
fi
