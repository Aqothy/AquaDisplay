#!/usr/bin/env zsh
set -euo pipefail

# Single authoritative local verification gate for AquaDisplay.
# Usage:
#   ./scripts/verify.sh          # Tier 1: fast local / pre-commit gate (~25s)
#   ./scripts/verify.sh --full   # Tier 2: full gate (10x fuzz + Lean + TLA+ trace + TSan + ASan)

ROOT="${0:A:h:h}"
cd "$ROOT"

FULL=0
for arg in "$@"; do
  case "$arg" in
    --full) FULL=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

find_java() {
  if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/java" ]]; then
    echo "${JAVA_HOME}/bin/java"; return 0
  fi
  if command -v java >/dev/null 2>&1 && java -version >/dev/null 2>&1; then
    command -v java; return 0
  fi
  if [[ -x /usr/libexec/java_home ]]; then
    local jh
    jh=$(/usr/libexec/java_home 2>/dev/null || true)
    if [[ -n "$jh" && -x "$jh/bin/java" ]]; then echo "$jh/bin/java"; return 0; fi
  fi
  local candidate
  for candidate in \
    /opt/homebrew/opt/openjdk*/bin/java(N) \
    /usr/local/opt/openjdk*/bin/java(N) \
    "${HOME}/.sdkman/candidates/java/current/bin/java"(N) \
    "${HOME}/.local/share/mise/installs/java"/*/bin/java(N); do
    if [[ -x "$candidate" ]]; then echo "$candidate"; return 0; fi
  done
  return 1
}

TOTAL_STEPS=7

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
if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --strict --quiet Sources Tests
  echo "    OK (0 violations)"
elif [[ "$FULL" -eq 1 ]]; then
  echo "FAIL: swiftlint not installed (brew install swiftlint)" >&2
  exit 1
else
  echo "    SwiftLint skipped (install with: brew install swiftlint)"
fi

echo "==> [3/${TOTAL_STEPS}] Unit tests, DEBUG invariants, CoreText/TextDiff/DataStructure oracles, StateMachine & Selection fuzzers"
TLA_TRACE_DIR=$(mktemp -d)
trap 'rm -rf "$TLA_TRACE_DIR"' EXIT
if [[ "$FULL" -eq 1 ]]; then
  AQUADISPLAY_FUZZ_SCALE=10 AQUADISPLAY_TLA_TRACE_OUT="${TLA_TRACE_DIR}/TraceData.tla" swift test
else
  AQUADISPLAY_TLA_TRACE_OUT="${TLA_TRACE_DIR}/TraceData.tla" swift test
fi
echo "    OK"

echo "==> [4/${TOTAL_STEPS}] iOS Simulator build (0 warnings enforced)"
if command -v xcodebuild >/dev/null 2>&1; then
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
elif [[ "$FULL" -eq 1 ]]; then
  echo "FAIL: xcodebuild required in --full mode" >&2
  exit 1
else
  echo "    iOS build skipped (xcodebuild not found)"
fi

echo "==> [5/${TOTAL_STEPS}] Formal proofs (Lean 4, TLA+ model checks & Swift-to-TLA+ trace validation)"
if grep -rn '\bsorry\b' Specs/lean/AquaProofs/ >/dev/null 2>&1; then
  echo "FAIL: sorry found in Specs/lean/AquaProofs/" >&2
  exit 1
fi
if command -v lake >/dev/null 2>&1; then
  (cd Specs/lean && lake build)
  echo "    Lean 4 proofs: OK (0 sorry, warnings-as-errors)"
elif [[ "$FULL" -eq 1 ]]; then
  echo "FAIL: lake (Lean 4) required in --full mode (run 'make doctor' for setup)" >&2
  exit 1
else
  echo "    Lean 4 skipped (lake not found; run 'make doctor')"
fi

TLA_JAR="${TLA2TOOLS_JAR:-${HOME}/.cache/tla/tla2tools.jar}"
JAVA_BIN=$(find_java || true)
if [[ -f "$TLA_JAR" && -n "$JAVA_BIN" ]]; then
  for cfg in Specs/tla/*.cfg; do
    mod="${cfg%.cfg}.tla"
    "$JAVA_BIN" -XX:+UseParallelGC -cp "$TLA_JAR" tlc2.TLC -workers auto -cleanup -config "$cfg" "$mod"
  done
  if [[ ! -f "${TLA_TRACE_DIR}/TraceData.tla" ]]; then
    echo "FAIL: Swift test did not export ${TLA_TRACE_DIR}/TraceData.tla" >&2
    exit 1
  fi
  cp Specs/tla/trace/TraceControllerQueue.tla Specs/tla/trace/TraceControllerQueue.cfg "$TLA_TRACE_DIR/"
  "$JAVA_BIN" -XX:+UseParallelGC -cp "$TLA_JAR" tlc2.TLC -workers auto -cleanup \
    -config "${TLA_TRACE_DIR}/TraceControllerQueue.cfg" "${TLA_TRACE_DIR}/TraceControllerQueue.tla"
  echo "    TLA+ TLC model checks + Swift trace validation: OK"
elif [[ "$FULL" -eq 1 ]]; then
  echo "FAIL: Java + tla2tools.jar required in --full mode (run 'make doctor' or 'make setup-tla')" >&2
  exit 1
else
  echo "    TLA+ TLC skipped (run 'make doctor' or 'make setup-tla')"
fi

if [[ "$FULL" -eq 1 ]]; then
  echo "==> [6/${TOTAL_STEPS}] Thread Sanitizer (TSan) on concurrency & state-machine suites"
  swift test --sanitize=thread --filter "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests"
  echo "    OK"

  echo "==> [7/${TOTAL_STEPS}] Address Sanitizer (ASan) on AquaText, render, selection & data-structure suites"
  swift test --sanitize=address --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|TextEngineAndRendererTests|TextFormattingAndBridgeTests|ParagraphDirectionTests|ASCIILineBreakParityTests|DataStructureOracleTests|RegressionTests|LayoutQueueAndRenderTests|SelectionAndMounterFuzzTests"
  echo "    OK"
else
  echo "==> [6/${TOTAL_STEPS}] TSan skipped in fast mode (run 'make verify-full')"
  echo "==> [7/${TOTAL_STEPS}] ASan skipped in fast mode (run 'make verify-full')"
fi

echo "ALL CHECKS PASSED"
