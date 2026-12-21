# AquaDisplay Agent Contract

This repository is designed so autonomous agents can make changes safely and verify them end-to-end without manual QA.

## Mandatory Verification Gate

Before finishing any change or creating a commit, run:

```sh
make verify        # or ./scripts/verify.sh
```

For architectural, concurrency, or PR-ready changes, run the full Tier 2 gate:

```sh
make verify-full   # or ./scripts/verify.sh --full
```

Run `make help` for individual targets (`test`, `lint`, `ios`, `proofs`, `fuzz`, `tsan`, `asan`, `bench`).

A change is **not done** unless `./scripts/verify.sh` exits `0` with:
- **0 compiler warnings** on macOS and iOS Simulator,
- **0 SwiftLint violations** (including all custom architectural rules in `.swiftlint.yml`),
- **All unit tests, `#if DEBUG` invariants, Core Text differential oracles, data-structure oracles, and shrinkable state-machine fuzz tests passing**,
- **All Lean 4 proofs building with zero `sorry`** (`Specs/lean`), and TLA+ specs passing in CI (`Specs/tla`).

## Non-Negotiable Architectural Invariants

1. **FIFO Queue Ordering (`LayoutQueue`)**
   - Never spawn bare `Task { await queue... }` calls from `DisplayController`. Always route commands through `LayoutQueue`'s synchronous FIFO mailbox (`enqueueUrgent`, `enqueueBackfill`, `enqueueResumeBackfill`, `enqueueCancelAll`). Enforced by SwiftLint (`no_unstructured_queue_task`) and `Specs/lean/AquaProofs/QueueGenerations.lean`.
2. **Derived Frame-Update Lifecycle (`DisplayController`)**
   - `host?.setNeedsFrameUpdates(_:)` may only be called from `DisplayController.updateFrameUpdates()` (enforced by SwiftLint `no_direct_frame_updates`).
   - `lastRequestedFrameUpdates == desiredFrameUpdates` is asserted automatically in `#if DEBUG` at every `finishUpdate()` exit (`DisplayController+Invariants.swift`).
   - Any mutation that changes `viewportTop` (including `jumpToEnd` / `stepEndJump`) must run `viewportDidMove()` and `requestPlacement()`.
   - Never conflate `itemWidth == 0` with initial layout (`isAwaitingInitialAlignment`).
   - Never set `backfill = .needsRebuild` while `isAwaitingInitialAlignment == true`.
3. **Single-Source Core Text Geometry (`AquaText`)**
   - Never use `CTRunGetPositions` for run x-origin or baseline offset outside `ParagraphMeasurer.swift` (GPOS combining marks break it; enforced by SwiftLint `no_ctrun_positions_outside_measurer`).
   - Always use `TextLayoutEngine.visualStartX(of:lineX:isRTL:)` + `CTRunGetTypographicBounds` for visual run positions and `TextLayoutEngine.baselineOffset(of:)` for baseline shifts.
   - Always trim trailing whitespace & ignorables before `CTLineCreateTruncatedLine` so Core Text's trailing-whitespace budget cannot overflow `availableWidth`.
   - Never split paragraphs on `0x0A` alone; handle `\r\n`, `\r`, `\n`, `\u{2028}`, `\u{2029}` consistently (enforced by SwiftLint `no_raw_lf_only_split_in_controller`).
4. **Resettable Layer State (`DisplayItemLayer`)**
   - Keep all per-mounted-item metadata inside `DisplayItemLayer.MountedState` so `resetForReuse()` cannot forget a field.
5. **Selection Semantics (`DisplayController`)**
   - Distinguish `orderedSelection() != nil` (valid selection, including a collapsed caret) from `hasNonEmptySelection` (non-empty range suitable for copy/menu actions).
6. **Performance & Optimization Discipline**
   - Before removing or rewriting any fast path, read `docs/simplification-log.md` (if present) and verify Release performance with `Tools/Bench` (`swift build --package-path Tools/Bench -c release -Xswiftc -enable-testing`).
7. **Formal Specs Must Stay Accurate**
   - When changing `ItemIndex`, `ListLayout`/`WaterfallLayout` spatial search, `ResizeAnchor`/`ReadingPlace`, `LayoutQueue` generations, `DisplayController` lifecycle/backfill, or `BandSurfacePool`/`DisplayBandLayer`, update the corresponding spec in `Specs/lean/` or `Specs/tla/` and re-verify.
