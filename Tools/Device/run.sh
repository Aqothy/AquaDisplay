#!/usr/bin/env zsh
set -euo pipefail

# Runs the package tests, real touches, and VoiceOver on the connected iPhone or iPad, unlocked:
#   Tools/Device/run.sh                                                              # everything
#   Tools/Device/run.sh AquaTextTests TouchTests/TouchTests/testFlingsDropNoFrames   # some of it
# DEVICE=<udid> picks another device or a simulator, TEAM=<id> another signing team.

cd "${0:A:h}"
DEVICE=${DEVICE:-$(xcrun xctrace list devices 2>&1 | grep -oE '\([0-9A-F]{8}-[0-9A-F]{16}\)' | head -1 | tr -d '()')}
TEAM=${TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamManagerLastSelectedTeamID)}
xcodebuild test -project Device.xcodeproj -scheme Device -destination "id=$DEVICE" -derivedDataPath ../../.build/device \
  -allowProvisioningUpdates -parallel-testing-enabled NO -collect-test-diagnostics never DEVELOPMENT_TEAM="$TEAM" \
  SWIFT_OPTIMIZATION_LEVEL=-O OTHER_SWIFT_FLAGS='$(inherited) -warnings-as-errors -assert-config Debug' \
  ${@/#/-only-testing:} 2>&1 |
  grep -E "error:|✘|↳|Test run with|Test Case.*(passed|failed)|Shrunk|\*\* TEST"
