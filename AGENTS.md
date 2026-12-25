# AquaDisplay

- `make check` (about 20 s) while you edit, and `make only ARGS=<name>` for one test. `make verify` (about 1 min) must pass before a change is done: run it once, then, not after each edit. Each skips checks that passed on the same files. `make help` lists single checks.
- Slow tests are bugs, as most of the time here goes into builds and tests. If a check prints `SLOW`, or your tests add over 2 s, make them faster in the same change, and say how long the check took before and after. Never raise the limit.
- Tests wait for a condition, never for a fixed time, and never load the CPU to provoke a race: do the racy thing many times instead. Those that must take long get a process of their own in `all_tests`.
- A new build directory builds everything again. Use those of `make`, and for an older version one worktree that you keep, never copies in `/tmp`.
- Write long output to a file and search that. Don't run a check again to see more of it.
- Shut down only a simulator that you booted: others may be using theirs.
- A bug fix starts with a test that fails without it. Never weaken a check to make it pass.
- Test new behavior with random input against Apple's result or a simple slow version. If a function breaks twice, redesign it.
- `make bench` before removing or rewriting a fast path.

Accessibility must be what Apple's own views give, on both platforms. UI tests and agents drive apps through it too.

- `make mac` and `make voiceover` use the real VoiceOver. Run them after a change to rows, overlays, scrolling, or what they tell it.
- What a row shows, it must also tell VoiceOver, as `NSTextField` or `UILabel` would: text, links, headings, images. Compare with those in a test.
- Controls are real views in overlays. Never draw one.
- VoiceOver keeps its place by the element object. Reuse a row's and a link's element by ID, and never give a view to another item while VoiceOver is on (macOS).
- Don't animate a jump: Reduce Motion and VoiceOver can't have it, and rows get their real heights on the way.

Rules that no check fully covers:

- After changing `viewportTop`, call `viewportDidMove()` and `requestPlacement()`.
- Paragraphs end at `\r\n`, `\r`, `\n`, U+2028, and U+2029.
- A caret is a selection too: `orderedSelection() != nil` isn't `hasNonEmptySelection`.
