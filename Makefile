.PHONY: help verify verify-full build test lint ios proofs lean tla fuzz tsan asan bench

help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

verify: ## Tier 1 fast gate: 0-warning build, strict lint, tests+oracles+fuzz, iOS build, Lean & TLA+ (~25s)
	@./scripts/verify.sh

verify-full: ## Tier 2 PR gate: 10x fuzz/oracles, TSan, iOS build, Lean & TLA+ (~60s)
	@./scripts/verify.sh --full

build: ## Build macOS package + tests
	@swift build --build-tests

test: ## Run full Swift test suite (unit, DEBUG invariants, oracles, state-machine fuzzer)
	@swift test

lint: ## Run SwiftLint strict (including custom architectural guardrail rules)
	@swiftlint lint --strict --quiet Sources Tests

ios: ## Build iOS Simulator target (0 warnings enforced)
	@xcodebuild -scheme AquaDisplay-Package -destination 'generic/platform=iOS Simulator' -derivedDataPath "$${TMPDIR:-/tmp}/aqua-dd-ios" OTHER_SWIFT_FLAGS='$$(inherited) -warnings-as-errors' build -quiet

lean: ## Build & machine-check all Lean 4 proofs (0 sorry)
	@cd Specs/lean && lake build

tla: ## Model-check all TLA+ specs with TLC (requires a JDK + TLA2TOOLS_JAR or ~/.cache/tla/tla2tools.jar)
	@TLA_JAR="$${TLA2TOOLS_JAR:-$$HOME/.cache/tla/tla2tools.jar}"; \
	JAVA_BIN=""; \
	if [ -n "$${JAVA_HOME:-}" ] && [ -x "$$JAVA_HOME/bin/java" ]; then JAVA_BIN="$$JAVA_HOME/bin/java"; \
	elif command -v java >/dev/null 2>&1 && java -version >/dev/null 2>&1; then JAVA_BIN="$$(command -v java)"; \
	elif [ -x /usr/libexec/java_home ] && JH="$$(/usr/libexec/java_home 2>/dev/null)" && [ -x "$$JH/bin/java" ]; then JAVA_BIN="$$JH/bin/java"; \
	else for c in /opt/homebrew/opt/openjdk*/bin/java /usr/local/opt/openjdk*/bin/java "$$HOME/.local/share/mise/installs/java"/*/bin/java; do [ -x "$$c" ] && JAVA_BIN="$$c" && break; done; fi; \
	test -f "$$TLA_JAR" || { echo "Missing $$TLA_JAR (download tla2tools.jar or set TLA2TOOLS_JAR)"; exit 1; }; \
	test -n "$$JAVA_BIN" || { echo "Missing Java runtime (install OpenJDK or set JAVA_HOME)"; exit 1; }; \
	for cfg in Specs/tla/*.cfg; do \
		"$$JAVA_BIN" -XX:+UseParallelGC -cp "$$TLA_JAR" tlc2.TLC -workers auto -cleanup -config "$$cfg" "$${cfg%.cfg}.tla"; \
	done

proofs: lean tla ## Run both Lean 4 proofs and TLA+ model checks

fuzz: ## Run extended fuzz & oracle suite (override SCALE=25)
	@AQUADISPLAY_FUZZ_SCALE=$${SCALE:-10} swift test --filter "CoreTextDifferentialOracleTests|DataStructureOracleTests|StateMachineFuzzTests|EngineFuzzTests"

tsan: ## Run Thread Sanitizer on concurrency & state-machine suites
	@swift test --sanitize=thread --filter "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests"

asan: ## Run Address Sanitizer on text, render & data-structure suites
	@swift test --sanitize=address --filter "AquaTextTests|DataStructureOracleTests|RegressionTests|LayoutQueueAndRenderTests"

bench: ## Build and run Release microbenchmarks (Tools/Bench)
	@swift build --package-path Tools/Bench -c release -Xswiftc -enable-testing && Tools/Bench/.build/release/aqua-bench
