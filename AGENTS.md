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
- Prefer a simulator to the connected iPhone, which someone uses. Only it can show late frames and memory, and one run is enough: a test that needs a second run is a bug.

Accessibility must be what Apple's own views give, on both platforms, as UI tests and agents drive apps through it too. What a row shows, it must also tell VoiceOver: compare with `NSTextField` or `UILabel` in a test. After a change to rows, overlays, scrolling, or what they tell it, run `make voiceover` and `make mac`, which use the real VoiceOver. After a change to gestures or selection on iOS, run `make touches`.
