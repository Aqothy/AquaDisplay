.PHONY: help check only verify hooks test ios device voiceover touches mac lint tsan bench document

help: ## Show these targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

check: ## Lint and quick macOS tests, for while you edit
	@nice ./scripts/verify.sh lint fast_tests

only: ## The quick macOS tests whose names match ARGS, such as ARGS=ReaderInputTests/voiceOver
	@nice swift test --scratch-path .build/fast --disable-xctest --disable-index-store -debug-info-format none \
		-Xswiftc -warnings-as-errors --filter "$(ARGS)"

verify: ## Every check that needs only this Mac and didn't pass on the same files before (FORCE=1 runs all)
	@nice ./scripts/verify.sh

hooks: ## Run `make verify` before every git push
	@git config core.hooksPath scripts/hooks

device: ## Run the tests, real touches, and VoiceOver on the connected iPhone
	@./Tools/Device/run.sh $(ARGS)

voiceover: ## Walk the iPhone's VoiceOver through a chat and its links, on the simulator that is running
	@VOICEOVER=1 TEAM=none DEVICE=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1) \
		./Tools/Device/run.sh TouchTests/TouchTests/testVoiceOverReadsRowsInOrder TouchTests/TouchTests/testVoiceOverGoesToLinks

touches: ## Compare random touches with Apple's text view, on the simulator that is running (SEED=n repeats a run)
	@TEST_RUNNER_SEED=$(SEED) TEAM=none DEVICE=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1) \
		./Tools/Device/run.sh TouchTests/TouchTests/testTouchesDoWhatAppleDoes

mac: ## Use a list in a real window, then compare VoiceOver in one with Apple's views, which speaks and takes the screen
	@swift build --package-path Tools/Mac && Tools/Mac/.build/debug/aqua-mac storm && Tools/Mac/.build/debug/aqua-mac voiceover

test: ## macOS tests under Address Sanitizer, whose random ones run SCALE times longer (default 4)
	@nice ./scripts/verify.sh mac_tests

ios: ## iOS tests and real touches on a simulator
	@nice ./scripts/verify.sh ios_tests

lint: ## SwiftLint, and checks that nothing is silenced
	@nice ./scripts/verify.sh lint

tsan: ## Concurrency, host, and state machine tests under Thread Sanitizer
	@nice ./scripts/verify.sh tsan

bench: ## Release benchmarks, or those of ARGS=fastpaths, session, audit, deep, extreme, or images
	@swift build --package-path Tools/Bench -c release -Xswiftc -enable-testing && Tools/Bench/.build/release/aqua-bench $(ARGS)

document: ## Measure a Markdown document of 10 MB and one of 100 MB in a real window that stays out of the way
	@swift build --package-path Tools/Mac -c release -Xswiftc -enable-testing
	@for size in 10 100; do Tools/Mac/.build/release/aqua-mac document $$size || exit 1; done
