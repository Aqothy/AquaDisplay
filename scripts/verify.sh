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

fail() { echo "FAIL: $1" >&2; exit 1; }

# A test process can stop early and still exit 0 (Swift's async main does when a nested AppKit event
# loop stops the run loop), and a filter can match nothing. So every run that starts must report
# that at least one test passed.
require_finished_tests() {
  local started=$(grep -c "Test run started" "$1") passed=$(grep -cE "Test run with [1-9][0-9]* tests? .*passed" "$1")
  (( started > 0 && started == passed )) || fail "$started test run(s) started but $passed finished with passing tests"
  ! grep -E "(Test|Suite) .* skipped" "$1" || fail "tests were skipped"
}

# Builds and runs the tests, in a directory for each kind so that every build stays incremental, without the
# index and debug data that nothing here reads. HostHistoryTests keeps one thread busy for longer than all
# others take, so its $2 seeds are shared by $3 processes.
swift_test() {
  local kind=$1 seeds=$2 processes=$3 part job jobs=() failed=0; shift 3
  local build=(--scratch-path ".build/$kind" --disable-index-store -debug-info-format none -Xswiftc -warnings-as-errors)
  [[ $kind == tsan ]] && build+=(--sanitize=thread) || build+=(--sanitize=address)
  swift build --build-tests $build
  test_process $build --skip HostHistoryTests "$@" & jobs+=($!)
  for part in {1..$processes}; do
    AQUADISPLAY_FUZZ_SEED=$(seq -s , $part $processes $seeds) test_process $build --filter HostHistoryTests & jobs+=($!)
  done
  for job in $jobs; do wait $job || failed=1; done
  return $failed
}

# Every allocation takes a lock of the sanitizer's, so with more tests at once most of the CPU goes to waiting for it.
test_process() {
  local log=$(mktemp "$WORK/test.XXXXXX")
  swift test --skip-build --ignore-lock --experimental-maximum-parallelization-width 4 "$@" 2>&1 | tee "$log"
  require_finished_tests "$log"
}

# The grep covers what a SwiftLint comment could silence, and tests that never run.
lint() {
  swiftlint lint --strict --quiet Sources Tests
  ! grep -rnE 'swiftlint:disable|\.disabled\(|\.enabled\(|withKnownIssue|arguments: \[\]|#if (false|NEVER)' Sources Tests ||
    fail "a check is silenced"
}

# Under Address Sanitizer, and optimized as apps get it. The random tests run longer here than elsewhere.
mac_tests() {
  export AQUADISPLAY_OPTIMIZED=1 AQUADISPLAY_FUZZ_SCALE=${SCALE:-4}
  swift_test mac $((10 * AQUADISPLAY_FUZZ_SCALE)) 3
}

# The same tests in an app on a simulator, then real touches, without those that need a real device:
# how smoothly it scrolls, and Siri. The simulator stays up, as booting takes longer than the tests.
ios_tests() {
  local simulator=$({ xcrun simctl list devices booted; xcrun simctl list devices available; } |
    awk '/iPhone/ && !found++ && match($0, /[0-9A-F-]{36}/) { print substr($0, RSTART, RLENGTH) }')
  xcrun simctl bootstatus "$simulator" -b
  local touches=(ListShrinksUnderAFinger StreamedReplyStaysInPlace LongPressSelectsAndCopies) log="$WORK/ios.log"
  DEVICE=$simulator TEAM=none Tools/Device/run.sh PackageTests TouchTests/TouchTests/test$^touches | tee "$log"
  (( $(grep -c "Test run with [1-9].*passed" "$log") == 1 )) || fail "not all package tests ran"
  (( $(grep -c "Test Case.*passed" "$log") == $#touches )) || fail "not all touch tests ran"
}

# Not optimized: with array code inlined, TSan reports even `mutex.withLock { $0 }` as a race.
tsan() {
  swift_test tsan 10 2 --filter \
    "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests"
}

# As apps compile the package: without DEBUG.
bench_build() {
  swift build --package-path Tools/Bench -c release --scratch-path .build/bench --disable-index-store -debug-info-format none \
    -Xswiftc -enable-testing -Xswiftc -Onone
}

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
    { grep -E "error:|warning:|✘|↳|Shrunk|SUMMARY|FAIL" "$out" || tail -40 "$out"; } |
      grep -vE "↳ (///|Testing Library|Target Platform)" | cut -c1-400 | head -60
  fi
}

if (( $# )); then run "$@"; else run lint ios_tests mac_tests "tsan bench_build"; fi
