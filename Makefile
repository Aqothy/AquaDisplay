.PHONY: help doctor setup-tla verify verify-full build test lint ios proofs lean tla fuzz tsan asan bench

TLA_JAR ?= $(HOME)/.cache/tla/tla2tools.jar
TLA_URL ?= https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar

define FIND_JAVA
JAVA_BIN=""; \
if [ -n "$${JAVA_HOME:-}" ] && [ -x "$$JAVA_HOME/bin/java" ]; then JAVA_BIN="$$JAVA_HOME/bin/java"; \
elif command -v java >/dev/null 2>&1 && java -version >/dev/null 2>&1; then JAVA_BIN="$$(command -v java)"; \
elif [ -x /usr/libexec/java_home ] && JH="$$(/usr/libexec/java_home 2>/dev/null)" && [ -x "$$JH/bin/java" ]; then JAVA_BIN="$$JH/bin/java"; \
else for c in /opt/homebrew/opt/openjdk*/bin/java /usr/local/opt/openjdk*/bin/java "$$HOME/.sdkman/candidates/java/current/bin/java" "$$HOME/.local/share/mise/installs/java"/*/bin/java; do [ -x "$$c" ] && JAVA_BIN="$$c" && break; done; fi
endef

help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

doctor: ## Check local toolchain availability and print setup instructions for missing tools
	@echo "Checking AquaDisplay verification toolchain..."
	@command -v swift >/dev/null 2>&1 && echo "  [OK] swift      $$(swift --version 2>/dev/null | head -1)" || echo "  [MISSING] swift      (install Xcode / Command Line Tools)"
	@command -v xcodebuild >/dev/null 2>&1 && echo "  [OK] xcodebuild $$(xcodebuild -version | head -1)" || echo "  [MISSING] xcodebuild (install Xcode for iOS Simulator builds)"
	@command -v swiftlint >/dev/null 2>&1 && echo "  [OK] swiftlint  $$(swiftlint version)" || echo "  [MISSING] swiftlint  (brew install swiftlint)"
	@command -v lake >/dev/null 2>&1 && echo "  [OK] lake       $$(lake --version | head -1)" || echo "  [MISSING] lake       (curl https://elan.lean-lang.org/elan-init.sh -sSf | sh)"
	@$(FIND_JAVA); \
	if [ -n "$$JAVA_BIN" ]; then echo "  [OK] java       $$JAVA_BIN"; else echo "  [MISSING] java       (brew install openjdk or set JAVA_HOME)"; fi
	@if [ -f "$${TLA2TOOLS_JAR:-$(TLA_JAR)}" ]; then echo "  [OK] tla2tools  $${TLA2TOOLS_JAR:-$(TLA_JAR)}"; else echo "  [MISSING] tla2tools  (run: make setup-tla)"; fi

setup-tla: ## Download tla2tools.jar to ~/.cache/tla/tla2tools.jar for local TLA+ verification
	@mkdir -p "$(dir $(TLA_JAR))"
	@curl -fsSL "$(TLA_URL)" -o "$(TLA_JAR)"
	@echo "Installed $(TLA_JAR)"

verify: ## Tier 1 fast gate: 0-warning build, strict lint, tests+oracles+fuzz, iOS build, Lean & TLA+ (~25s)
	@./scripts/verify.sh

verify-full: ## Tier 2 full gate: 10x fuzz/oracles, iOS, Lean, TLA+ trace check, TSan & ASan (~90s)
	@./scripts/verify.sh --full

build: ## Build macOS package + tests
	@swift build --build-tests

test: ## Run full Swift test suite (unit, DEBUG invariants, oracles, state-machine & selection fuzzers)
	@swift test

lint: ## Run SwiftLint strict (including custom architectural guardrail rules)
	@swiftlint lint --strict --quiet Sources Tests

ios: ## Build iOS Simulator target (0 warnings enforced)
	@xcodebuild -scheme AquaDisplay-Package -destination 'generic/platform=iOS Simulator' -derivedDataPath "$${TMPDIR:-/tmp}/aqua-dd-ios" OTHER_SWIFT_FLAGS='$$(inherited) -warnings-as-errors' build -quiet

lean: ## Build & machine-check all Lean 4 proofs (0 sorry, warnings-as-errors)
	@cd Specs/lean && lake build

tla: ## Model-check all TLA+ specs and validate a real Swift DisplayController trace with TLC
	@TLA_JAR_PATH="$${TLA2TOOLS_JAR:-$(TLA_JAR)}"; \
	$(FIND_JAVA); \
	test -f "$$TLA_JAR_PATH" || { echo "Missing $$TLA_JAR_PATH (run: make setup-tla)"; exit 1; }; \
	test -n "$$JAVA_BIN" || { echo "Missing Java runtime (brew install openjdk or set JAVA_HOME)"; exit 1; }; \
	for cfg in Specs/tla/*.cfg; do \
		"$$JAVA_BIN" -XX:+UseParallelGC -cp "$$TLA_JAR_PATH" tlc2.TLC -workers auto -cleanup -config "$$cfg" "$${cfg%.cfg}.tla"; \
	done; \
	TMP_TLA=$$(mktemp -d); trap 'rm -rf "$$TMP_TLA"' EXIT; \
	cp Specs/tla/trace/TraceControllerQueue.tla Specs/tla/trace/TraceControllerQueue.cfg "$$TMP_TLA/"; \
	AQUADISPLAY_TLA_TRACE_OUT="$$TMP_TLA/TraceData.tla" swift test --filter "StateMachineFuzzTests/controllerTraceRefinesTLASpec"; \
	"$$JAVA_BIN" -XX:+UseParallelGC -cp "$$TLA_JAR_PATH" tlc2.TLC -workers auto -cleanup -config "$$TMP_TLA/TraceControllerQueue.cfg" "$$TMP_TLA/TraceControllerQueue.tla"

proofs: lean tla ## Run both Lean 4 proofs and TLA+ model/trace checks

fuzz: ## Run extended fuzz & oracle suites (override SCALE=25)
	@AQUADISPLAY_FUZZ_SCALE=$${SCALE:-10} swift test --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests|EngineFuzzTests"

tsan: ## Run Thread Sanitizer on concurrency & state-machine suites
	@swift test --sanitize=thread --filter "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests"

asan: ## Run Address Sanitizer on AquaText, render, selection & data-structure suites
	@swift test --sanitize=address --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|TextEngineAndRendererTests|TextFormattingAndBridgeTests|ParagraphDirectionTests|ASCIILineBreakParityTests|DataStructureOracleTests|RegressionTests|LayoutQueueAndRenderTests|SelectionAndMounterFuzzTests"

bench: ## Build and run Release microbenchmarks (Tools/Bench)
	@swift build --package-path Tools/Bench -c release -Xswiftc -enable-testing && Tools/Bench/.build/release/aqua-bench
