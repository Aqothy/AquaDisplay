/-
  Machine-checked proofs for `ReadingPlace` scroll anchoring and `ResizeAnchor` inset preservation.
  Mirrors `Sources/AquaDisplay/Controller/DisplayController.swift` (`ResizeAnchor`) and
  `Sources/AquaDisplay/Controller/DisplayController+ReadingPlace.swift`.
-/

namespace AquaProofs.ScrollAndResize

/-- Integer-coordinate model of `ResizeAnchor`'s negative-offset preservation (fixed in `e69a249`). -/
def captureResizeOffset (viewportTop frameMinY : Int) : Int :=
  viewportTop - frameMinY

def restoreResizeTop (newFrameMinY offset : Int) : Int :=
  if offset < 0 then
    max 0 (newFrameMinY + offset)
  else
    newFrameMinY + offset

/-- When anchored at the top of an inset layout (`viewportTop = 0`, `frameMinY = inset > 0`),
    resizing without changing top inset restores `viewportTop = 0` (never jumps forward to `inset`). -/
theorem resizeAnchor_preserves_top_inset (inset : Int) (hpos : 0 < inset) :
    restoreResizeTop inset (captureResizeOffset 0 inset) = 0 := by
  unfold captureResizeOffset restoreResizeTop
  simp [hpos]
  omega

/-- For any gap above an anchor (`viewportTop < frameMinY`), restoring with the same `frameMinY`
    recovers the exact non-negative `viewportTop`. -/
theorem resizeAnchor_preserves_gap (viewportTop frameMinY : Int)
    (hnonneg : 0 ≤ viewportTop) (hgap : viewportTop < frameMinY) :
    restoreResizeTop frameMinY (captureResizeOffset viewportTop frameMinY) = viewportTop := by
  unfold captureResizeOffset restoreResizeTop
  have hneg : viewportTop - frameMinY < 0 := by omega
  simp [hneg]
  omega

/-- `ReadingPlace` scroll anchoring: if an anchor moves from `oldMinY` to `newMinY`, adjusting
    `viewportTop` to `newMinY + (oldTop - oldMinY)` keeps the anchor's screen coordinate
    `frameMinY - viewportTop` strictly invariant (0 px visual jump). -/
theorem readingPlace_zero_visual_shift (oldTop oldMinY newMinY : Int) :
    let offsetIntoItem := oldTop - oldMinY
    let newTop := newMinY + offsetIntoItem
    newMinY - newTop = oldMinY - oldTop := by
  omega

end AquaProofs.ScrollAndResize
