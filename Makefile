.PHONY: help check verify hooks test ios device voiceover mac lint tsan bench document sim-down

export JOBS ?= $(shell echo $$(( ($$(getconf _NPROCESSORS_ONLN) + 1) / 2 )))
SWIFT_FAST := -j $(JOBS) --disable-index-store -debug-info-format none

help: ## Show these targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

check: ## Fast macOS edit-loop tests (unoptimized, no sanitizer, SCALE=1)
	@nice ./scripts/verify.sh fast_check

verify: ## Every check that needs only this Mac (skips unchanged checks; FORCE=1 reruns all)
	@nice ./scripts/verify.sh

hooks: ## Run `make verify` before every git push
	@git config core.hooksPath scripts/hooks

device: ## Run the tests, real touches, and VoiceOver on the connected iPhone
	@AQUADISPLAY_OPTIMIZED=1 ./Tools/Device/run.sh $(ARGS)

voiceover: ## Walk the iPhone's VoiceOver through a chat, on the simulator that is running
	@VOICEOVER=1 TEAM=none DEVICE=$$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1) \
		./Tools/Device/run.sh TouchTests/TouchTests/testVoiceOverReadsRowsInOrder

mac: ## Use a list in a real window, then walk VoiceOver through one, which speaks and takes the screen
	@nice swift build --package-path Tools/Mac --scratch-path .build/mac-tool $(SWIFT_FAST) && .build/mac-tool/debug/aqua-mac storm && .build/mac-tool/debug/aqua-mac voiceover

test: ## macOS tests under Address Sanitizer, whose random ones run SCALE times longer (default 4)
	@nice ./scripts/verify.sh mac_tests

ios: ## iOS tests and real touches on a simulator
	@nice ./scripts/verify.sh ios_tests

lint: ## SwiftLint, and checks that nothing is silenced
	@nice ./scripts/verify.sh lint

tsan: ## Concurrency, host, and state machine tests under Thread Sanitizer
	@nice ./scripts/verify.sh tsan

bench: ## Release benchmarks, or those of ARGS=fastpaths, session, audit, deep, extreme, or images
	@nice swift build --package-path Tools/Bench -c release --scratch-path .build/bench-rel $(SWIFT_FAST) -Xswiftc -enable-testing && .build/bench-rel/release/aqua-bench $(ARGS)

document: ## Measure a Markdown document of 10 MB and one of 100 MB in a real window that stays out of the way
	@nice swift build --package-path Tools/Mac -c release --scratch-path .build/mac-rel $(SWIFT_FAST) -Xswiftc -enable-testing
	@for size in 10 100; do .build/mac-rel/release/aqua-mac document $$size || exit 1; done

sim-down: ## Shut down booted iOS simulators to reclaim ~2.7 GB RAM
	@xcrun simctl shutdown all
