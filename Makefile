.PHONY: help doctor setup-tla verify verify-full build test lint ios proofs lean tla fuzz tsan asan bench

TLA_JAR ?= $(HOME)/.cache/tla/tla2tools.jar
TLA_URL ?= https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar

help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

doctor: ## Check required verification tools
	@command -v swift >/dev/null && echo "  [OK] swift" || echo "  [MISSING] swift"
	@command -v xcodebuild >/dev/null && echo "  [OK] xcodebuild" || echo "  [MISSING] xcodebuild"
	@command -v swiftlint >/dev/null && echo "  [OK] swiftlint" || echo "  [MISSING] swiftlint (brew install swiftlint)"
	@command -v lake >/dev/null && echo "  [OK] lake" || echo "  [MISSING] lake (elan)"
	@java -version >/dev/null 2>&1 && echo "  [OK] java" || echo "  [MISSING] java (install a JDK and put java on PATH)"
	@test -f "$(TLA_JAR)" && echo "  [OK] tla2tools" || echo "  [MISSING] tla2tools (run: make setup-tla)"

setup-tla: ## Download tla2tools.jar to ~/.cache/tla/tla2tools.jar
	@mkdir -p "$(dir $(TLA_JAR))" && curl -fsSL "$(TLA_URL)" -o "$(TLA_JAR)"

verify: ## Fast local gate: build, lint, tests, iOS build, Lean & TLA+ (~16s)
	@./scripts/verify.sh

verify-full: ## Full gate: 10x fuzz/oracles, iOS, Lean, TLA+ trace, TSan & ASan (~60s)
	@./scripts/verify.sh --full

build: ## Build macOS package + tests
	@swift build --build-tests

test: ## Run full Swift test suite
	@swift test

lint: ## Run SwiftLint strict
	@swiftlint lint --strict --quiet Sources Tests

ios: ## Build iOS Simulator target (0 warnings enforced)
	@xcodebuild -scheme AquaDisplay-Package -destination 'generic/platform=iOS Simulator' -derivedDataPath "$${TMPDIR:-/tmp}/aqua-dd-ios" OTHER_SWIFT_FLAGS='$$(inherited) -warnings-as-errors' build -quiet

lean: ## Build Lean 4 proofs (0 sorry, warnings-as-errors)
	@cd Specs/lean && lake build

tla: ## Run TLA+ model checks and Swift-to-TLA+ trace validation
	@for cfg in Specs/tla/*.cfg; do java -XX:+UseParallelGC -cp "$(TLA_JAR)" tlc2.TLC -workers auto -cleanup -config "$$cfg" "$${cfg%.cfg}.tla" || exit 1; done
	@TMP_TLA=$$(mktemp -d); trap 'rm -rf "$$TMP_TLA"' EXIT; \
	cp Specs/tla/trace/TraceControllerQueue.* "$$TMP_TLA/" && \
	AQUADISPLAY_TLA_TRACE_OUT="$$TMP_TLA/TraceData.tla" swift test --filter "StateMachineFuzzTests/controllerTraceRefinesTLASpec" && \
	java -XX:+UseParallelGC -cp "$(TLA_JAR)" tlc2.TLC -workers auto -cleanup -config "$$TMP_TLA/TraceControllerQueue.cfg" "$$TMP_TLA/TraceControllerQueue.tla"

proofs: lean tla ## Run both Lean 4 and TLA+ checks

fuzz: ## Run extended fuzz & oracle suites (override SCALE=25)
	@AQUADISPLAY_FUZZ_SCALE=$${SCALE:-10} swift test --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests|EngineFuzzTests"

tsan: ## Run Thread Sanitizer on concurrency & state-machine suites
	@swift test --sanitize=thread --filter "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests"

asan: ## Run Address Sanitizer on AquaText, render, selection & data-structure suites
	@swift test --sanitize=address --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|TextEngineAndRendererTests|TextFormattingAndBridgeTests|ParagraphDirectionTests|ASCIILineBreakParityTests|DataStructureOracleTests|RegressionTests|LayoutQueueAndRenderTests|SelectionAndMounterFuzzTests"

bench: ## Build and run Release microbenchmarks (Tools/Bench)
	@swift build --package-path Tools/Bench -c release -Xswiftc -enable-testing && Tools/Bench/.build/release/aqua-bench
