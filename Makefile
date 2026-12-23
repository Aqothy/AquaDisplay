.PHONY: help doctor verify verify-full build test lint ios fuzz tsan asan bench

help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

doctor: ## Check required verification tools
	@command -v swift >/dev/null && echo "  [OK] swift" || echo "  [MISSING] swift"
	@command -v xcodebuild >/dev/null && echo "  [OK] xcodebuild" || echo "  [MISSING] xcodebuild"
	@command -v swiftlint >/dev/null && echo "  [OK] swiftlint" || echo "  [MISSING] swiftlint (brew install swiftlint)"

verify: ## Fast local gate: build, lint, tests, iOS build
	@./scripts/verify.sh

verify-full: ## Full gate: 10x fuzz/oracles, iOS, TSan & ASan
	@./scripts/verify.sh --full

build: ## Build macOS package + tests
	@swift build --build-tests

test: ## Run full Swift test suite
	@swift test

lint: ## Run SwiftLint strict
	@swiftlint lint --strict --quiet Sources Tests

ios: ## Build iOS Simulator target (0 warnings enforced)
	@xcodebuild -scheme AquaDisplay-Package -destination 'generic/platform=iOS Simulator' -derivedDataPath "$${TMPDIR:-/tmp}/aqua-dd-ios" OTHER_SWIFT_FLAGS='$$(inherited) -warnings-as-errors' build -quiet

fuzz: ## Run extended fuzz & oracle suites (override SCALE=25)
	@AQUADISPLAY_FUZZ_SCALE=$${SCALE:-10} swift test --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests|EngineFuzzTests"

tsan: ## Run Thread Sanitizer on concurrency & state-machine suites
	@swift test --sanitize=thread --filter "LayoutQueueAndRenderTests|RegressionTests|DataStructureOracleTests|StateMachineFuzzTests|SelectionAndMounterFuzzTests"

asan: ## Run Address Sanitizer on AquaText, render, selection & data-structure suites
	@swift test --sanitize=address --filter "CoreTextDifferentialOracleTests|TextDiffAndRenderOracleTests|TextEngineAndRendererTests|TextFormattingAndBridgeTests|ParagraphDirectionTests|ASCIILineBreakParityTests|DataStructureOracleTests|RegressionTests|LayoutQueueAndRenderTests|SelectionAndMounterFuzzTests"

bench: ## Build and run Release microbenchmarks (Tools/Bench)
	@swift build --package-path Tools/Bench -c release -Xswiftc -enable-testing && Tools/Bench/.build/release/aqua-bench
