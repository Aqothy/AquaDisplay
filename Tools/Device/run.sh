#!/usr/bin/env zsh
set -euo pipefail

# Runs the package tests, real touches, and VoiceOver on the connected iPhone or iPad, unlocked:
#   Tools/Device/run.sh                                                              # everything
#   Tools/Device/run.sh PackageTests TouchTests/TouchTests/testFlingsDropNoFrames    # some of it
# DEVICE=<udid> picks another device or a simulator, TEAM=<id> another signing team. WIDTH=<n> runs n package
# tests at once: some hold a thread for a while, and enough of them would stop everything on a phone's few.
# All is optimized, as readers get it, with the assertions of a debug build.
# ACTION=build-for-testing only builds, and ACTION=test-without-building runs what that built.
# VOICEOVER=1 has VoiceOver on in a simulator meanwhile, which has no Siri to turn it on:
#   VOICEOVER=1 DEVICE=<udid> Tools/Device/run.sh TouchTests/TouchTests/testVoiceOverReadsRowsInOrder

cd "${0:A:h}"
DEVICE=${DEVICE:-$(xcrun xctrace list devices 2>&1 | grep -oE '\([0-9A-F]{8}-[0-9A-F]{16}\)' | head -1 | tr -d '()')}
TEAM=${TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamManagerLastSelectedTeamID)}
voiceover() {
  xcrun simctl spawn "$DEVICE" defaults write com.apple.Accessibility VoiceOverTouchEnabled -bool $1
  xcrun simctl spawn "$DEVICE" notifyutil -p com.apple.accessibility.cache.vot
  xcrun simctl spawn "$DEVICE" launchctl ${=2} user/foreground/com.apple.VoiceOverTouch
}
if [[ -n ${VOICEOVER:-} ]]; then
  trap 'voiceover false "kill TERM"' EXIT
  voiceover true kickstart
fi
TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=${WIDTH:-1} xcodebuild ${ACTION:-test} -project Device.xcodeproj -scheme Device -destination "id=$DEVICE" -derivedDataPath ../../.build/device \
  -resultBundlePath "../../.build/device/Logs/Test/$(date +%F-%H%M%S)-$$.xcresult" \
  -allowProvisioningUpdates -collect-test-diagnostics never DEVELOPMENT_TEAM="$TEAM" \
  OTHER_SWIFT_FLAGS='$(inherited) -warnings-as-errors -assert-config Debug' SWIFT_OPTIMIZATION_LEVEL=-O COMPILER_INDEX_STORE_ENABLE=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO ENABLE_PREVIEWS=NO \
  ${@/#/-only-testing:} 2>&1 |
  grep -E "error:|✘|↳|Test run with|Test Case.*(passed|failed)|Shrunk|\*\* TEST"
