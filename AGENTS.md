# AquaDisplay

- `make check` while you edit, or `make only ARGS=<name>` for one test. `make verify` once, before a change is done. `make help` lists the rest.
- Slow checks are bugs: if one prints `SLOW`, or your tests add over 2 s, fix that in the same change. Never raise the limit.
- Tests wait for a condition, never for a fixed time, and never load the CPU to provoke a race.
- Write long output to a file and search that, instead of running a check again.
- For an older version keep one worktree: every new build directory builds everything again.
- Shut down only a simulator that you booted.
- A bug fix starts with a test that fails without it. Never weaken a check to make it pass.
- Test new behavior with random input against Apple's result or a simple slow version. If a function breaks twice, redesign it.
- `make bench` before removing or rewriting a fast path.

Accessibility must be what Apple's own views give, on both platforms. UI tests and agents drive apps through it too.

- `make mac` and `make voiceover` use the real VoiceOver. Run them after a change to rows, overlays, scrolling, or what they tell it.
- What a row shows, it must also tell VoiceOver, as `NSTextField` or `UILabel` would: text, links, headings, images. Compare with those in a test.
- Controls are real views in overlays. Never draw one.
- VoiceOver keeps its place by the element object. Reuse a row's and a link's element by ID, and never give a view to another item while VoiceOver is on (macOS).
- Don't animate jumps: Reduce Motion and VoiceOver can't have it.

Rules that no check fully covers:

- After changing `viewportTop`, call `viewportDidMove()` and `requestPlacement()`.
- Paragraphs end at `\r\n`, `\r`, `\n`, U+2028, and U+2029.
- A caret is a selection too: `orderedSelection() != nil` isn't `hasNonEmptySelection`.
