# AquaDisplay

- `make verify` must pass before a change is done. `make help` lists single checks.
- A bug fix starts with a test that fails without it. Never weaken a check to make it pass.
- Test new behavior with random input against Apple's result or a simple slow version. If a function breaks twice, redesign it.
- `make bench` before removing or rewriting a fast path.

Rules the compiler and SwiftLint only partly check:

- Send work to `LayoutQueue` only through its `enqueue…` functions.
- After changing `viewportTop`, call `viewportDidMove()` and `requestPlacement()`.
- Take run positions from `TextLayoutEngine.visualStartX`, never `CTRunGetPositions`.
- Paragraphs end at `\r\n`, `\r`, `\n`, U+2028, and U+2029.
- State of a mounted item lives in `DisplayItemLayer.MountedState`, so reuse resets it.
- A caret is a selection too: `orderedSelection() != nil` isn't `hasNonEmptySelection`.
