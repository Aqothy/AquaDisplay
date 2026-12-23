#!/usr/bin/env zsh
set -euo pipefail

# Single authoritative local verification gate for AquaDisplay.
# Usage:
#   ./scripts/verify.sh          # Tier 1: fast local / pre-commit gate (~16s)
#   ./scripts/verify.sh --full   # Tier 2: full gate (10x fuzz + TSan + ASan)

ROOT="${0:A:h:h}"
cd "$ROOT"

FULL=0
for arg in "$@"; do
  case "$arg" in
    --full) FULL=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

TOTAL_STEPS=6

echo "==> [1/${TOTAL_STEPS}] macOS build (0 warnings enforced)"
build_out=$(swift build --build-tests 2>&1) || { echo "$build_out"; exit 1; }
warnings=$(echo "$build_out" | grep -c "warning:" || true)
if [[ "$warnings" -ne 0 ]]; then
  echo "$build_out" | grep "warning:" | sort -u
  echo "FAIL: $warnings compiler warning(s) on macOS build" >&2
  exit 1
fi
echo "    OK (0 warnings)"

echo "==> [2/${TOTAL_STEPS}] SwiftLint (including architectural guardrail rules)"
swiftlint lint --strict --quiet Sources Tests
echo "    OK (0 violations)"

echo "==> [3/${TOTAL_STEPS}] Unit tests, DEBUG invariants, oracles & fuzzers"
if [[ "$FULL" -eq 1 ]]; then
  AQUADISPLAY_FUZZ_SCALE=10 swift test
else
  swift test
fi
echo "    OK"

echo "==> [4/${TOTAL_STEPS}] iOS Simulator build (0 warnings enforced)"
ios_out=$(xcodebuild -scheme AquaDisplay-Package \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "${TMPDIR:-/tmp}/aqua-dd-ios" \
  OTHER_SWIFT_FLAGS='$(inherited) -warnings-as-errors' \
  build 2>&1) || { echo "$ios_out" | grep -E "error:|warning:" | head -40; exit 1; }
ios_warnings=$(echo "$ios_out" | grep -cE "^/.+warning:" || true)
if [[ "$ios_warnings" -ne 0 ]]; then
  echo "$ios_out" | grep -E "^/.+warning:" | sort -u
  echo "FAIL: $ios_warnings compiler warning(s) on iOS Simulator build" >&2
  exit 1
fi
echo "    OK (0 warnings)"

if [[ "$FULL" -eq 1 ]]; then
  echo "==> [5/${TOTAL_STEPS}] Thread Sanitizer (TSan)"
  swift test --sanitize=thread --filter "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests"
  echo "    OK"

  echo "==> [6/${TOTAL_STEPS}] Address Sanitizer (ASan)"
  swift test --sanitize=address --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|TextEngineAndRendererTests|TextFormattingAndBridgeTests|ParagraphDirectionTests|ASCIILineBreakParityTests|DataStructureOracleTests|RegressionTests|LayoutQueueAndRenderTests|SelectionAndMounterFuzzTests"
  echo "    OK"
else
  echo "==> [5/${TOTAL_STEPS}] TSan skipped in fast mode (run 'make verify-full')"
  echo "==> [6/${TOTAL_STEPS}] ASan skipped in fast mode (run 'make verify-full')"
fi

echo "ALL CHECKS PASSED"
