/-
  Machine-checked proofs for `ListLayout` and `WaterfallLayout` spatial query soundness.
  Mirrors `Sources/AquaDisplay/Layout/ListLayout.swift` and `WaterfallLayout.swift`.
-/

namespace AquaProofs.SpatialLayout

/-- A vertical interval `[minY, maxY)` with `minY ≤ maxY`. -/
structure VSpan where
  minY : Nat
  maxY : Nat
  valid : minY ≤ maxY
  deriving Repr

/-- Half-open vertical overlap `[a.minY, a.maxY) ∩ [qMin, qMax) ≠ ∅`. -/
def overlaps (s : VSpan) (qMin qMax : Nat) : Prop :=
  s.maxY > qMin ∧ s.minY < qMax

/-- Running prefix maximum of `maxY` over `0..i` (mirrors `WaterfallLayout.prefixMaxBottom`). -/
def prefixMaxBottom (spans : List VSpan) : List Nat :=
  go 0 spans
where
  go (acc : Nat) : List VSpan → List Nat
    | [] => []
    | s :: rest =>
      let next := max acc s.maxY
      next :: go next rest

private theorem go_length (acc : Nat) (spans : List VSpan) :
    (prefixMaxBottom.go acc spans).length = spans.length := by
  induction spans generalizing acc with
  | nil => rfl
  | cons s rest ih => simp [prefixMaxBottom.go, ih]

theorem prefixMaxBottom_length (spans : List VSpan) :
    (prefixMaxBottom spans).length = spans.length :=
  go_length 0 spans

private theorem go_ge_acc (acc : Nat) (spans : List VSpan) (i : Nat) (h : i < spans.length) :
    acc ≤ (prefixMaxBottom.go acc spans)[i]'(by rw [go_length]; exact h) := by
  induction spans generalizing acc i with
  | nil => simp at h
  | cons s rest ih =>
    cases i with
    | zero =>
      simp [prefixMaxBottom.go]
      exact Nat.le_max_left _ _
    | succ k =>
      have hk : k < rest.length := by simpa using h
      have hrec := ih (max acc s.maxY) k hk
      have hacc : acc ≤ max acc s.maxY := Nat.le_max_left _ _
      exact Nat.le_trans hacc hrec

private theorem go_ge_elem (acc : Nat) (spans : List VSpan) (i : Nat) (h : i < spans.length) :
    (spans[i]'h).maxY ≤ (prefixMaxBottom.go acc spans)[i]'(by rw [go_length]; exact h) := by
  induction spans generalizing acc i with
  | nil => simp at h
  | cons s rest ih =>
    cases i with
    | zero =>
      simp [prefixMaxBottom.go]
      exact Nat.le_max_right _ _
    | succ k =>
      have hk : k < rest.length := by simpa using h
      exact ih (max acc s.maxY) k hk

private theorem go_monotone (acc : Nat) (spans : List VSpan) (i j : Nat)
    (hij : i ≤ j) (hj : j < spans.length) :
    (prefixMaxBottom.go acc spans)[i]'(by rw [go_length]; omega) ≤
    (prefixMaxBottom.go acc spans)[j]'(by rw [go_length]; exact hj) := by
  induction spans generalizing acc i j with
  | nil => simp at hj
  | cons s rest ih =>
    cases i with
    | zero =>
      cases j with
      | zero => exact Nat.le_refl _
      | succ k =>
        have hk : k < rest.length := by simpa using hj
        exact go_ge_acc (max acc s.maxY) rest k hk
    | succ ki =>
      cases j with
      | zero => omega
      | succ kj =>
        have hkj : kj < rest.length := by simpa using hj
        exact ih (max acc s.maxY) ki kj (by omega) hkj

/-- `prefixMaxBottom` is monotonically non-decreasing, justifying binary search. -/
theorem prefixMaxBottom_monotone (spans : List VSpan) (i j : Nat)
    (hij : i ≤ j) (hj : j < spans.length) :
    (prefixMaxBottom spans)[i]'(by rw [prefixMaxBottom_length]; omega) ≤
    (prefixMaxBottom spans)[j]'(by rw [prefixMaxBottom_length]; exact hj) :=
  go_monotone 0 spans i j hij hj

/-- Lower-bound pruning soundness: if `prefixMaxBottom[k] ≤ qMin`, no item `i ≤ k` can overlap
    `[qMin, qMax)`. Thus binary search on `prefixMaxBottom` never misses an overlapping tall card. -/
theorem waterfall_lower_bound_sound (spans : List VSpan) (i k qMin qMax : Nat)
    (hik : i ≤ k) (hk : k < spans.length)
    (hcut : (prefixMaxBottom spans)[k]'(by rw [prefixMaxBottom_length]; exact hk) ≤ qMin) :
    ¬ overlaps (spans[i]'(by omega)) qMin qMax := by
  intro hov
  have helem := go_ge_elem 0 spans i (by omega)
  have hmono := prefixMaxBottom_monotone spans i k hik hk
  have hmax : (spans[i]'(by omega)).maxY ≤ qMin := Nat.le_trans helem (Nat.le_trans hmono hcut)
  exact Nat.not_lt.mpr hmax hov.1

/-- Upper-bound pruning soundness: when `minY` is monotonically non-decreasing (as in both
    `ListLayout` and `WaterfallLayout`), once `spans[k].minY ≥ qMax`, no item `i ≥ k` overlaps. -/
theorem waterfall_upper_bound_sound (spans : List VSpan) (k i qMin qMax : Nat)
    (hmono : ∀ a b (ha : a < spans.length) (hb : b < spans.length), a ≤ b → (spans[a]'ha).minY ≤ (spans[b]'hb).minY)
    (hki : k ≤ i) (hi : i < spans.length)
    (hcut : qMax ≤ (spans[k]'(by omega)).minY) :
    ¬ overlaps (spans[i]'hi) qMin qMax := by
  intro hov
  have hle := hmono k i (by omega) hi hki
  have hge : qMax ≤ (spans[i]'hi).minY := Nat.le_trans hcut hle
  exact Nat.not_lt.mpr hge hov.2

end AquaProofs.SpatialLayout
