# AquaDisplay Agent Contract

This repository is designed so autonomous agents can make changes safely and verify them end-to-end locally without manual QA.

## Mandatory Verification Gate

Before finishing any change or creating a commit, run:

```sh
make verify        # or ./scripts/verify.sh
```

For architectural, concurrency, or release-ready changes, run the full Tier 2 gate:

```sh
make verify-full   # or ./scripts/verify.sh --full
```

Run `make help` for individual targets (`doctor`, `setup-tla`, `test`, `lint`, `ios`, `proofs`, `fuzz`, `tsan`, `asan`, `bench`).

A change is **not done** unless `make verify` exits `0` with:
- **0 compiler warnings** on macOS and iOS Simulator,
- **0 SwiftLint violations** (including all custom architectural rules in `.swiftlint.yml`),
- **All unit tests, `#if DEBUG` invariants, Core Text & pixel-level `TextDiff` differential oracles, data-structure oracles, and shrinkable state-machine/selection/mounter fuzz tests passing**,
- **All Lean 4 proofs building with zero `sorry`** (`Specs/lean`, warnings-as-errors), and **TLA+ model checks + Swift-to-TLA+ trace validation passing** (`Specs/tla`).

## Non-Negotiable Architectural Invariants

1. **FIFO Queue Ordering (`LayoutQueue`)**
   - `LayoutQueue`'s actor methods (`submit`, `setBackfill`, `resumeBackfillIfNeeded`, `cancelAll`) are `private`. Always route commands through the synchronous FIFO mailbox (`enqueueUrgent`, `enqueueBackfill`, `enqueueResumeBackfill`, `enqueueCancelAll`). Enforced by the Swift compiler, SwiftLint (`no_unstructured_queue_task`), and `Specs/lean/AquaProofs/QueueGenerations.lean`.
2. **Simple, Type-Enforced Lifecycle States (`DisplayController`, `FollowState`)**
   - `DisplayController.phase` separates `.awaitingReveal(RevealState)` from `.active(backfill: BackfillState)` so backfill cannot leave `.idle` while awaiting reveal and reveal-only state (`pendingRestore`, `clockStart`, `timeoutTask`) cannot outlive reveal.
   - `FollowState` is a 3-case enum (`.following`, `.pausedForExpansion`, `.detached`) with no illegal boolean combinations.
   - `host?.setNeedsFrameUpdates(_:)` may only be called from `DisplayController.updateFrameUpdates()` (enforced by SwiftLint `no_direct_frame_updates`).
   - `lastRequestedFrameUpdates == desiredFrameUpdates` is asserted automatically in `#if DEBUG` at every `finishUpdate()` exit (`DisplayController+Invariants.swift`).
   - Any mutation that changes `viewportTop` (including `jumpToEnd` / `stepEndJump`) must run `viewportDidMove()` and `requestPlacement()`.
   - Never conflate `itemWidth == 0` with initial layout (`isAwaitingInitialAlignment`).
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
   - Before removing or rewriting any fast path, verify Release performance with `make bench` (`Tools/Bench`).
7. **Formal Specs Must Stay Accurate**
   - When changing `ItemIndex`, `ListLayout`/`WaterfallLayout` spatial search, `ResizeAnchor`/`ReadingPlace`, `LayoutQueue` generations, `DisplayController` lifecycle/backfill, or `BandSurfacePool`/`DisplayBandLayer`, update the corresponding spec in `Specs/lean/` or `Specs/tla/` and re-verify (`make proofs`).
