#!/usr/bin/env zsh
set -euo pipefail

# Runs the package tests, real touches, and VoiceOver on the connected iPhone or iPad, unlocked:
#   Tools/Device/run.sh                                                              # everything
#   Tools/Device/run.sh PackageTests TouchTests/TouchTests/testFlingsDropNoFrames    # some of it
# DEVICE=<udid> picks another device or a simulator, TEAM=<id> another signing team. WIDTH=<n> runs n package
# tests at once: some hold a thread for a while, and enough of them would stop everything on a phone's few.

cd "${0:A:h}"
DEVICE=${DEVICE:-$(xcrun xctrace list devices 2>&1 | grep -oE '\([0-9A-F]{8}-[0-9A-F]{16}\)' | head -1 | tr -d '()')}
TEAM=${TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamManagerLastSelectedTeamID)}
TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=${WIDTH:-1} xcodebuild test -project Device.xcodeproj -scheme Device -destination "id=$DEVICE" -derivedDataPath ../../.build/device \
  -allowProvisioningUpdates -collect-test-diagnostics never DEVELOPMENT_TEAM="$TEAM" \
  OTHER_SWIFT_FLAGS='$(inherited) -warnings-as-errors' COMPILER_INDEX_STORE_ENABLE=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO \
  ${@/#/-only-testing:} 2>&1 |
  grep -E "error:|✘|↳|Test run with|Test Case.*(passed|failed)|Shrunk|\*\* TEST"
