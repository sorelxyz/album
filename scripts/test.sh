#!/bin/zsh
# Runs the RollKit package tests. Extra arguments go to `swift test`, e.g. --filter PreviewEngineTests
set -euo pipefail
cd "${0:A:h}/../Packages/RollKit"

swift test "$@"
