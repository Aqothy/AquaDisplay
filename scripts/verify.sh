#!/usr/bin/env zsh
set -euo pipefail

# Every check, or only those named, which are the functions below:
#   scripts/verify.sh
#   scripts/verify.sh lint tsan
#   FORCE=1 scripts/verify.sh    # also those that passed before, with other random seeds
#
# A check that passed isn't run again until a file it reads changes. Checks run at low priority and with
# half of the cores each (JOBS), so the machine stays usable.

cd "${0:A:h:h}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unset AQUADISPLAY_FUZZ_SEED  # replays only the seeds it lists
JOBS=${JOBS:-$(( ($(getconf _NPROCESSORS_ONLN) + 1) / 2 ))}

fail() { echo "FAIL: $1" >&2; exit 1; }

# A test process can stop early and still exit 0 (Swift's async main does when a nested AppKit event
# loop stops the run loop), and a filter can match nothing. So every run that starts must report
# that at least one test passed.
require_finished_tests() {
  local started=$(grep -c "Test run started" "$1") passed=$(grep -cE "Test run with [1-9][0-9]* tests? .*passed" "$1")
  (( started > 0 && started == passed )) || fail "$started test run(s) started but $passed finished with passing tests"
  ! grep -E "(Test|Suite) .* skipped" "$1" || fail "tests were skipped"
}

# Builds $2 and runs its tests, in a directory for each kind so that every build stays incremental, without the
# index and debug data that nothing here reads. Each further argument is a process, JOBS of which run at a time:
# how many tests it runs at once, and which. HostHistoryTests keeps the main thread busy for longer than all others
# take, so more processes share its seeds. Each run takes other seeds, to try other histories; a failure names the
# seed that replays it.
swift_test() {
  local kind=$1 target=$2 first=$RANDOM scale=${AQUADISPLAY_FUZZ_SCALE:-1} part log failed=0 slow=45; shift 2
  local build="-j $JOBS --scratch-path .build/$kind --disable-xctest --disable-index-store -debug-info-format none -Xswiftc -warnings-as-errors"
  case $kind in
    fast) slow=15 ;;
    mac) build+=" --sanitize=address" ;;
    tsan) build+=" --sanitize=thread" ;;
  esac
  swift build ${=target} ${=build}
  local run="swift test --skip-build --ignore-lock $build --experimental-maximum-parallelization-width"
  local parts=("$run "$^@)
  for part in {0..$scale}; do
    parts+=("AQUADISPLAY_FUZZ_SEED=$(seq -s , $((first + part)) $((scale + 1)) $((first + 10 * scale - 1))) $run 1 --test-product AquaDisplayTests --filter HostHistoryTests")
  done
  print -rN -- $parts | xargs -0 -n 1 -P "$JOBS" sh -c "{ echo \"\$0\"; eval \"\$0\"; } > '$WORK/$kind.'\$\$.log 2>&1" || failed=1
  cat $WORK/$kind.*.log
  for log in $WORK/$kind.*.log; do
    require_finished_tests "$log"
    # About twice what the longest takes. It fails nothing, as a busy machine is slow too.
    awk -v slow=$slow 'NR == 1 { sub(/.*--test-product /, ""); name = $0 }
      /Test run with/ && $(NF - 1) > slow { print "  SLOW  " $(NF - 1) "s, over " slow "s: " name }' "$log"
  done
  return $failed
}

# The suites that take longest have a process each, and all others of a product share one. Most of AquaDisplay's wait, so
# many run at once. The rest compute, and with Address Sanitizer wait for the one lock that every allocation takes.
all_tests() {
  local display='EngineFuzzTests|Image.*Tests/' text='CoreTextDifferentialOracleTests'
  swift_test $1 --build-tests "16 --test-product AquaDisplayTests --filter ReaderInputTests" \
    "16 --test-product AquaDisplayTests --skip 'HostHistoryTests|ReaderInputTests|$display'" \
    "2 --test-product AquaDisplayTests --filter "${(s:|:)^display} \
    "2 --test-product AquaTextTests --filter "${(s:|:)^text} "2 --test-product AquaTextTests --skip '$text'"
}

# Not optimized and without a sanitizer, for while you edit.
fast_tests() {
  all_tests fast
}

# Under Address Sanitizer, and optimized as apps get it. The random tests run longer here than elsewhere.
mac_tests() {
  export AQUADISPLAY_OPTIMIZED=1 AQUADISPLAY_FUZZ_SCALE=${SCALE:-4}
  all_tests mac
}

# Not optimized: with array code inlined, TSan reports even `mutex.withLock { $0 }` as a race.
tsan() {
  swift_test tsan "--product AquaDisplayTests" \
    "4 --test-product AquaDisplayTests --filter 'LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests'"
}

# The grep covers what a SwiftLint comment could silence, and tests that never run.
lint() {
  swiftlint lint --strict --quiet Sources Tests
  ! grep -rnE 'swiftlint:disable|\.disabled\(|\.enabled\(|withKnownIssue|arguments: \[\]|#if (false|NEVER)' Sources Tests ||
    fail "a check is silenced"
}

# The same tests in an app on a simulator, then real touches, without those that need a real device: how smoothly it
# scrolls, and Siri. The last two touch tests, which take the longest, have a second simulator. Both stay up, as booting
# takes longer than the tests. Touches run again only if what they touch changed, not for a change to the package's tests.
ios_tests() {
  local touches=(TouchTests/TouchTests/test{ListShrinksUnderAFinger,StreamedReplyStaysInPlace,ScrollsRightAfterATap,OpensALinkAtOnce,ScrollBarShowsNoEmptyRows,LongPressSelectsAndCopies,LongPressShowsTheMenuOfWhatIsUnderIt,HandleAtTheEdgeScrolls})
  local simulator job=() failed=0 log="$WORK/ios.log" touched=$(state touches)
  if passed_before touches $touched; then touches=(); fi
  # The iPhone Duo's simulator doesn't turn its screen.
  local simulators=($({ xcrun simctl list devices booted; xcrun simctl list devices available; } |
    awk '/iPhone/ && !/iPhone Duo/ && match($0, /[0-9A-F-]{36}/) && !seen[$0 = substr($0, RSTART, RLENGTH)]++ && ++found <= 2'))
  (( $#simulators == 2 )) || fail "it takes two iPhone simulators"
  for simulator in $simulators; do xcrun simctl bootstatus $simulator -b; done
  export TEAM=none WIDTH=8
  ACTION=build-for-testing DEVICE=$simulators[1] Tools/Device/run.sh
  export ACTION=test-without-building
  if (( $#touches )); then DEVICE=$simulators[2] Tools/Device/run.sh $touches[-2,-1] > "$WORK/ios.2" & job=($!); fi
  DEVICE=$simulators[1] Tools/Device/run.sh PackageTests $touches[1,-3] > "$WORK/ios.1" || failed=1
  wait $job || failed=1
  cat "$WORK"/ios.[12](N) | tee "$log"
  (( $(grep -c "Test run with [1-9].*passed" "$log") == 1 )) || fail "not all package tests ran"
  (( $(grep -c "Test Case.*passed" "$log") == $#touches )) || fail "not all touch tests ran"
  (( failed || ! $#touches )) || passed touches $touched
  return $failed
}

# As apps compile the package: without DEBUG.
bench_build() {
  swift build --package-path Tools/Bench -c release -j "$JOBS" --scratch-path .build/bench --disable-index-store -debug-info-format none \
    -Xswiftc -enable-testing -Xswiftc -Onone
}

# Prints the files that check $1 reads. What is in a folder for one platform isn't compiled for the other.
inputs() {
  case $1 in
    lint) git ls-files -coz --exclude-standard .swiftlint.yml Sources Tests ;;
    touches) git ls-files -coz --exclude-standard Sources Tools/Device ':!*/macOS/*' ;;
    ios_tests) git ls-files -coz --exclude-standard Sources Tests Tools/Device ':!*/macOS/*' ;;
    bench_build) git ls-files -coz --exclude-standard Sources Tools/Bench ':!*/iOS/*' ;;
    *) git ls-files -coz --exclude-standard Sources Tests ':!*/iOS/*' ;;
  esac
  print -rN Package.swift scripts/verify.sh
}

# What check $1 depends on, in one line. shasum fails for a file that was deleted and is still in Git's index, which
# changes the state too.
state() {
  { xcodebuild -version; swiftlint version; echo "${SCALE:-}"; inputs $1 | sort -zu | xargs -0 shasum 2>/dev/null || true } | shasum
}
passed() { mkdir -p .build/checked && print -r -- $2 > .build/checked/$1; }
passed_before() { [[ -z ${FORCE:-} && $2 == "$(cat .build/checked/$1 2>/dev/null)" ]]; }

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
  local start=$SECONDS out="$WORK/$1.out" state=$(state $1)
  if passed_before $1 $state; then
    echo "  OK    ${(r:12:)1} passed before"
    return
  fi
  $1 > "$out" 2>&1 &
  if wait $!; then
    passed $1 $state
    echo "  OK    ${(r:12:)1} $((SECONDS - start))s"
    grep '^  SLOW' "$out" || true
  else
    failed=1
    echo "  FAIL  $1"
    { grep -E "error:|warning:|✘|↳|Shrunk|SUMMARY|FAIL" "$out" || tail -40 "$out"; } |
      grep -vE "↳ (///|Testing Library|Target Platform)" | cut -c1-400 | head -60
  fi
}

if (( $# )); then run "$@"; else run lint ios_tests mac_tests "tsan bench_build"; fi
