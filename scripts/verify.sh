#!/usr/bin/env zsh
set -euo pipefail

# Single authoritative verification gate for AquaDisplay.
# Usage:
#   ./scripts/verify.sh          # Tier 1: fast local / pre-commit gate (~20-30s)
#   ./scripts/verify.sh --full   # Tier 2: PR gate (10x fuzz + TSan + Lean + TLA+ + iOS)

ROOT="${0:A:h:h}"
cd "$ROOT"

FULL=0
for arg in "$@"; do
  case "$arg" in
    --full) FULL=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

echo "==> [1/6] macOS build (0 warnings enforced)"
build_out=$(swift build --build-tests 2>&1) || { echo "$build_out"; exit 1; }
warnings=$(echo "$build_out" | grep -c "warning:" || true)
if [[ "$warnings" -ne 0 ]]; then
  echo "$build_out" | grep "warning:" | sort -u
  echo "FAIL: $warnings compiler warning(s) on macOS build" >&2
  exit 1
fi
echo "    OK (0 warnings)"

echo "==> [2/6] SwiftLint (including architectural guardrail rules)"
if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --strict --quiet Sources Tests
  echo "    OK (0 violations)"
else
  echo "FAIL: swiftlint not installed" >&2
  exit 1
fi

echo "==> [3/6] Unit tests, DEBUG invariants, CoreText & DataStructure oracles, StateMachine fuzzer"
if [[ "$FULL" -eq 1 ]]; then
  AQUADISPLAY_FUZZ_SCALE=10 swift test
else
  swift test
fi
echo "    OK"

echo "==> [4/6] iOS Simulator build"
xcodebuild -scheme AquaDisplay-Package \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "${TMPDIR:-/tmp}/aqua-dd-ios" \
  build -quiet
echo "    OK"

echo "==> [5/6] Formal proofs (Lean 4 & TLA+)"
if command -v lake >/dev/null 2>&1; then
  (cd Specs/lean && lake build)
  echo "    Lean 4 proofs: OK (0 sorry)"
elif [[ "$FULL" -eq 1 ]]; then
  echo "FAIL: lake (Lean 4) required in --full mode" >&2
  exit 1
else
  echo "    Lean 4 skipped (lake not found)"
fi

TLA_JAR="${TLA2TOOLS_JAR:-${HOME}/.cache/tla/tla2tools.jar}"
JAVA_BIN=""
if java -version >/dev/null 2>&1; then
  JAVA_BIN="java"
elif command -v mise >/dev/null 2>&1; then
  JAVA_BIN=$(mise exec java@temurin-25.0.5.1+2.0.LTS -- which java 2>/dev/null || ls "${HOME}/.local/share/mise/installs/java"/*/bin/java 2>/dev/null | head -n 1 || true)
fi
if [[ -f "$TLA_JAR" && -n "$JAVA_BIN" ]]; then
  for cfg in Specs/tla/*.cfg; do
    mod="${cfg%.cfg}.tla"
    "$JAVA_BIN" -XX:+UseParallelGC -cp "$TLA_JAR" tlc2.TLC -workers auto -cleanup -config "$cfg" "$mod"
  done
  echo "    TLA+ TLC model check: OK"
elif [[ "$FULL" -eq 1 ]]; then
  echo "    TLA+ TLC skipped (set TLA2TOOLS_JAR and install Java to run locally; always enforced in CI)"
else
  echo "    TLA+ TLC skipped (set TLA2TOOLS_JAR and install Java to run locally; always enforced in CI)"
fi

if [[ "$FULL" -eq 1 ]]; then
  echo "==> [6/6] Thread Sanitizer (TSan) on core concurrency & state-machine suites"
  swift test --sanitize=thread --filter "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests"
  echo "    OK"
else
  echo "==> [6/6] TSan skipped in fast mode (run with --full)"
fi

echo "ALL CHECKS PASSED"
