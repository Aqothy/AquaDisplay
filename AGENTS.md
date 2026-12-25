# AquaDisplay

- Iterate with `make check` (fast, unoptimized, `SCALE=1`); `make verify` must pass before a change is done (skips unchanged checks; `FORCE=1 make verify` forces fresh seeds). `make help` lists single checks.
- For ad-hoc `swift build`/`swift test`, bound cores and skip index/DWARF (`-j 4 --disable-index-store -debug-info-format none`) and use a dedicated `--scratch-path` (never toggle `AQUADISPLAY_OPTIMIZED` in a shared `.build`). For repeated iOS test runs without code changes, pass `NO_BUILD=1` to `Tools/Device/run.sh`.
- Don't copy the repo into fresh `/tmp/*` dirs for read-only reviews or builds (SwiftPM has no global build cache); reuse one fixed worktree slot if an isolated copy is needed. Run `make sim-down` when done with iOS work to free ~2.7 GB RAM.
- A bug fix starts with a test that fails without it. Never weaken a check to make it pass.
- Test new behavior with random input against Apple's result or a simple slow version. If a function breaks twice, redesign it.
- `make bench` before removing or rewriting a fast path.

Rules the compiler and SwiftLint only partly check:

- After changing `viewportTop`, call `viewportDidMove()` and `requestPlacement()`.
- Take run positions from `TextLayoutEngine.visualStartX`, never `CTRunGetPositions`.
- Paragraphs end at `\r\n`, `\r`, `\n`, U+2028, and U+2029.
- State of a mounted item lives in `DisplayItemLayer.MountedState`, so reuse resets it.
- A caret is a selection too: `orderedSelection() != nil` isn't `hasNonEmptySelection`.
