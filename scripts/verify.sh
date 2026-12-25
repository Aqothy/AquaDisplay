#!/usr/bin/env zsh
set -euo pipefail

# Every check, or only those named, which are the functions below:
#   scripts/verify.sh
#   scripts/verify.sh lint tsan
#   FORCE=1 scripts/verify.sh        # bypass cached check stamps (fresh random seeds)
#
# Few run at once, bounded by JOBS (default: half the cores) and at low priority, so the machine
# stays usable alongside other work. Passing steps are stamped in .build/checked/ until a file
# they read changes.

cd "${0:A:h:h}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unset AQUADISPLAY_FUZZ_SEED  # replays only the seeds it lists
JOBS=${JOBS:-$(( ($(getconf _NPROCESSORS_ONLN) + 1) / 2 ))}
CHECKED=".build/checked"

fail() { echo "FAIL: $1" >&2; exit 1; }

# A test process can stop early and still exit 0 (Swift's async main does when a nested AppKit event
# loop stops the run loop), and a filter can match nothing. So every run that starts must report
# that at least one test passed.
require_finished_tests() {
  local started=$(grep -c "Test run started" "$1") passed=$(grep -cE "Test run with [1-9][0-9]* tests? .*passed" "$1")
  (( started > 0 && started == passed )) || fail "$started test run(s) started but $passed finished with passing tests"
  ! grep -E "(Test|Suite) .* skipped" "$1" || fail "tests were skipped"
}

# Builds $2 and runs its tests, in a directory for each kind so that every build stays incremental, without
# the index and debug data that nothing here reads. HostHistoryTests is @MainActor/.serialized so each
# shard uses only 1 thread; splitting its $3 seeds across $4 shards keeps sanitizer threads bounded while
# cutting wall time. Each run takes other seeds, to try other histories; a failure names the seed.
swift_test() {
  local kind=$1 target=$2 seeds=$3 shards=$4 first=$RANDOM part job jobs=() failed=0; shift 4
  local build=(-j "$JOBS" --scratch-path ".build/$kind" --disable-xctest --disable-index-store -debug-info-format none -Xswiftc -warnings-as-errors)
  [[ $kind == tsan ]] && build+=(--sanitize=thread) || build+=(--sanitize=address)
  swift build ${=target} $build
  if [[ $target == "--build-tests" ]]; then
    # Run AquaTextTests and AquaDisplayTests in separate processes so @MainActor suites don't share one main thread.
    test_process 2 $build --test-product AquaTextTests & jobs+=($!)
    test_process 2 $build --test-product AquaDisplayTests "$@" --skip HostHistoryTests & jobs+=($!)
  else
    test_process 2 $build "$@" --skip HostHistoryTests & jobs+=($!)
  fi
  for part in {1..$shards}; do
    AQUADISPLAY_FUZZ_SEED=$(seq -s , $((first + part)) "$shards" $((first + seeds))) test_process 1 $build --test-product AquaDisplayTests --filter HostHistoryTests & jobs+=($!)
  done
  for job in $jobs; do wait $job || failed=1; done
  return $failed
}

# Every allocation takes a lock of the sanitizer's, so with more tests at once most of the CPU goes to waiting for it.
test_process() {
  local width=$1; shift
  local log=$(mktemp "$WORK/test.XXXXXX")
  swift test --skip-build --ignore-lock --experimental-maximum-parallelization-width "$width" "$@" 2>&1 | tee "$log"
  require_finished_tests "$log"
}

# Fast macOS edit-loop check: unoptimized, no sanitizer, SCALE=1, separate scratch path.
# Sharded across processes so @MainActor suites don't serialize onto a single main thread.
fast_check() {
  unset AQUADISPLAY_OPTIMIZED
  export AQUADISPLAY_FUZZ_SCALE=${SCALE:-1}
  local build=(-j "$JOBS" --scratch-path ".build/fast" --disable-xctest --disable-index-store -debug-info-format none -Xswiftc -warnings-as-errors)
  local seeds=$((10 * AQUADISPLAY_FUZZ_SCALE)) first=$RANDOM part job jobs=() failed=0
  swift build --build-tests $build
  test_process 3 $build --test-product AquaTextTests & jobs+=($!)
  test_process 2 $build --test-product AquaDisplayTests --skip HostHistoryTests & jobs+=($!)
  for part in 1 2; do
    AQUADISPLAY_FUZZ_SEED=$(seq -s , $((first + part)) 2 $((first + seeds))) test_process 1 $build --test-product AquaDisplayTests --filter HostHistoryTests & jobs+=($!)
  done
  for job in $jobs; do wait $job || failed=1; done
  return $failed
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
  swift_test mac --build-tests $((10 * AQUADISPLAY_FUZZ_SCALE)) 3
}

# The same tests in an app on a simulator, then real touches, without those that need a real device:
# how smoothly it scrolls, and Siri. The simulator stays up, as booting takes longer than the tests.
ios_tests() {
  local simulator=$({ xcrun simctl list devices booted; xcrun simctl list devices available; } |
    awk '/iPhone/ && !found++ && match($0, /[0-9A-F-]{36}/) { print substr($0, RSTART, RLENGTH) }')
  xcrun simctl bootstatus "$simulator" -b
  local touches=(ListShrinksUnderAFinger StreamedReplyStaysInPlace LongPressSelectsAndCopies) log="$WORK/ios.log"
  DEVICE=$simulator TEAM=none WIDTH=3 JOBS=$JOBS Tools/Device/run.sh PackageTests TouchTests/TouchTests/test$^touches | tee "$log"
  (( $(grep -c "Test run with [1-9].*passed" "$log") == 1 )) || fail "not all package tests ran"
  (( $(grep -c "Test Case.*passed" "$log") == $#touches )) || fail "not all touch tests ran"
}

# Not optimized: with array code inlined, TSan reports even `mutex.withLock { $0 }` as a race.
tsan() {
  swift_test tsan "--product AquaDisplayTests" 10 2 --test-product AquaDisplayTests --filter \
    "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests"
}

# As apps compile the package: without DEBUG.
bench_build() {
  swift build --package-path Tools/Bench -c release -j "$JOBS" --scratch-path .build/bench --disable-index-store -debug-info-format none \
    -Xswiftc -enable-testing -Xswiftc -Onone
}

# Content hash of the exact files a check depends on. Platform/macOS/* and Platform/iOS/* are
# unconditionally #if-guarded, so edits to one platform's host don't invalidate the other.
step_hash() {
  local files=()
  case "$1" in
    lint)
      files=(.swiftlint.yml Sources Tests)
      find "${files[@]}" -type f ! -name '.DS_Store' -print0
      ;;
    mac_tests|tsan)
      find Package.swift scripts/verify.sh Sources Tests \
        -type f ! -path 'Sources/AquaDisplay/Platform/iOS/*' ! -name '.DS_Store' -print0
      ;;
    ios_tests)
      find Package.swift scripts/verify.sh Sources Tests Tools/Device \
        -type f ! -path 'Sources/AquaDisplay/Platform/macOS/*' ! -path 'Tests/AquaDisplayTests/MacDocumentHostTests.swift' \
        ! -path '*/xcuserdata/*' ! -name '.DS_Store' -print0
      ;;
    bench_build)
      find Package.swift scripts/verify.sh Sources Tools/Bench \
        -type f ! -path 'Sources/AquaDisplay/Platform/iOS/*' ! -path 'Tools/Bench/.build/*' ! -name '.DS_Store' -print0
      ;;
    *) return 1 ;;
  esac | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}'
}

# Runs each argument's checks one after another, beside those of the other arguments.
run() {
  local checks job jobs=() failed=0
  for checks in "$@"; do
    ( for check in ${=checks}; do report $check; done; exit $failed ) &
    jobs+=($!)
  done
  for job in $jobs; do wait $job || failed=1; done
  return $failed
}

report() {
  local start=$SECONDS out="$WORK/$1.out" hash="" stamp="$CHECKED/$1.sha"
  if [[ -z ${SCALE:-} ]] && hash=$(step_hash "$1" 2>/dev/null); then
    if [[ -z ${FORCE:-} && -f "$stamp" && "$(cat "$stamp")" == "$hash" ]]; then
      echo "  OK    ${(r:12:)1} 0s  (cached)"
      return 0
    fi
  fi
  $1 > "$out" 2>&1 &
  if wait $!; then
    if [[ -n "$hash" ]]; then
      mkdir -p "$CHECKED"
      print -r -- "$hash" > "$stamp"
    fi
    echo "  OK    ${(r:12:)1} $((SECONDS - start))s  $(grep -hoE '[0-9]+ tests? in [0-9]+ suites? passed' "$out" | sort -u | paste -sd+ - || true)"
  else
    failed=1
    echo "  FAIL  $1"
    { grep -E "error:|warning:|✘|↳|Shrunk|SUMMARY|FAIL" "$out" || tail -40 "$out"; } |
      grep -vE "↳ (///|Testing Library|Target Platform)" | cut -c1-400 | head -60
  fi
}

if (( $# )); then
  run "$@"
else
  # Keep the two heaviest build/RAM peaks (mac_tests ASan -O and ios_tests xcodebuild) in separate
  # stages so peak RAM and CPU stay bounded even alongside other agents.
  overall=0
  run lint "mac_tests bench_build" || overall=1
  JOBS=$(( JOBS > 3 ? 3 : JOBS )) run tsan ios_tests || overall=1
  exit $overall
fi
