#!/usr/bin/env zsh
set -euo pipefail

# Every check, or only those named, which are the functions below:
#   scripts/verify.sh
#   scripts/verify.sh lint tsan
#
# Few run at once, and at low priority, so the machine stays usable.

cd "${0:A:h:h}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unset AQUADISPLAY_FUZZ_SEED  # replays only the seeds it lists

# Optimized tests take a quarter of the time and run the code that ships; assertions stay on.
SWIFT=(-Xswiftc -O -Xswiftc -assert-config -Xswiftc Debug)

fail() { echo "FAIL: $1" >&2; exit 1; }

# A test process can stop early and still exit 0 (Swift's async main does when a nested AppKit event
# loop stops the run loop), and a filter can match nothing. So every run that starts must report
# that at least one test passed.
require_finished_tests() {
  local started=$(grep -c "Test run started" "$1") passed=$(grep -cE "Test run with [1-9][0-9]* tests? .*passed" "$1")
  (( started > 0 && started == passed )) || fail "$started test run(s) started but $passed finished with passing tests"
  ! grep -E "(Test|Suite) .* skipped" "$1" || fail "tests were skipped"
}

# Each kind of build has its own directory, so all of them stay incremental.
swift_test() {
  local log=$(mktemp "$WORK/test.XXXXXX")
  swift test --scratch-path ".build/$1" $SWIFT "${@:2}" 2>&1 | tee "$log"
  require_finished_tests "$log"
}

# The grep covers what a SwiftLint comment could silence, and tests that never run.
lint() {
  swiftlint lint --strict --quiet Sources Tests
  ! grep -rnE 'swiftlint:disable|\.disabled\(|\.enabled\(|withKnownIssue|arguments: \[\]|#if (false|NEVER)' Sources Tests ||
    fail "a check is silenced"
}

# The random tests run longer here than under the sanitizers.
mac_tests() { AQUADISPLAY_FUZZ_SCALE="${SCALE:-4}" swift_test gate -Xswiftc -warnings-as-errors; }

# The same tests in an app on a simulator, then real touches, without those that need a real device:
# how smoothly it scrolls, and Siri. The simulator stays up, as booting takes longer than the tests.
ios_tests() {
  local simulator=$({ xcrun simctl list devices booted; xcrun simctl list devices available; } |
    awk '/iPhone/ && !found++ && match($0, /[0-9A-F-]{36}/) { print substr($0, RSTART, RLENGTH) }')
  xcrun simctl bootstatus "$simulator" -b
  local touches=(ListShrinksUnderAFinger StreamedReplyStaysInPlace LongPressSelectsAndCopies) log="$WORK/ios.log"
  DEVICE=$simulator TEAM=none Tools/Device/run.sh AquaTextTests AquaDisplayTests TouchTests/TouchTests/test$^touches | tee "$log"
  (( $(grep -c "Test run with [1-9].*passed" "$log") == 2 )) || fail "not all package tests ran"
  (( $(grep -c "Test Case.*passed" "$log") == $#touches )) || fail "not all touch tests ran"
}

# Unoptimized: with array code inlined, TSan reports even `mutex.withLock { $0 }` as a race.
tsan() {
  SWIFT=()
  swift_test tsan --sanitize=thread --filter \
    "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests|HostHistoryTests"
}

asan() {
  swift_test asan --sanitize=address --filter \
    "AquaTextTests|DataStructureOracleTests|RegressionTests|LayoutQueueAndRenderTests|SelectionAndMounterFuzzTests|TextDocumentTests"
}

bench_build() { swift build --package-path Tools/Bench -c release -Xswiftc -enable-testing; }

# Runs each argument's checks one after another, beside those of the other arguments.
run() {
  local checks job jobs=() failed=0
  for checks in "$@"; do
    ( for check in ${=checks}; do report $check; done; exit $failed ) &
    jobs+=($!)
  done
  for job in $jobs; do wait $job || failed=1; done
  exit $failed
}

report() {
  local start=$SECONDS out="$WORK/$1.out"
  $1 > "$out" 2>&1 &
  if wait $!; then
    echo "  OK    ${(r:12:)1} $((SECONDS - start))s  $(grep -hoE '[0-9]+ tests? in [0-9]+ suites? passed' "$out" | sort -u | paste -sd+ - || true)"
  else
    failed=1
    echo "  FAIL  $1"
    { grep -E "error:|warning:|✘|↳|Shrunk|FAIL" "$out" || tail -40 "$out"; } | cut -c1-400 | head -60
  fi
}

if (( $# )); then run "$@"; else run lint ios_tests "mac_tests tsan" "asan bench_build"; fi
