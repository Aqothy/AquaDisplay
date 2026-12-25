# AquaDisplay

- `make verify` must pass before a change is done. `make help` lists single checks.
- A bug fix starts with a test that fails without it. Never weaken a check to make it pass.
- Test new behavior with random input against Apple's result or a simple slow version. If a function breaks twice, redesign it.
- `make bench` before removing or rewriting a fast path.

Accessibility must be what Apple's own views give, on both platforms. UI tests and agents drive apps through it too.

- `make mac` and `make voiceover` use the real VoiceOver. Run them after a change to rows, overlays, scrolling, or what they tell it.
- What a row shows, it must also tell VoiceOver, as `NSTextField` or `UILabel` would: text, links, headings, images. Compare with those in a test.
- Controls are real views in overlays. Never draw one.
- VoiceOver keeps its place by the element object. Reuse a row's and a link's element by ID, and never give a view to another item while VoiceOver is on (macOS).
- Animate only if `animatesJumps` allows it, as Reduce Motion and VoiceOver may not.

Rules the compiler and SwiftLint only partly check:

- After changing `viewportTop`, call `viewportDidMove()` and `requestPlacement()`.
- Take run positions from `TextLayoutEngine.visualStartX`, never `CTRunGetPositions`.
- Paragraphs end at `\r\n`, `\r`, `\n`, U+2028, and U+2029.
- State of a mounted item lives in `DisplayItemLayer.MountedState`, so reuse resets it.
- A caret is a selection too: `orderedSelection() != nil` isn't `hasNonEmptySelection`.
