/-
  Machine-checked proofs for `AquaDisplay`'s `ItemIndex` shift-log algebra.
  Mirrors `Sources/AquaDisplay/Controller/ItemIndex.swift` (`Edit`, `resolve`).
-/

namespace AquaProofs.ItemIndex

structure Edit where
  start : Nat
  removed : Nat
  added : Nat
  deriving Repr, DecidableEq

/-- Mirrors `ItemIndex.resolve(_:)` for a single logged splice `e`. -/
def applyEdit (idx : Nat) (e : Edit) : Option Nat :=
  if idx < e.start then
    some idx
  else if idx < e.start + e.removed then
    none
  else
    some (idx - e.removed + e.added)

/-- Replays a sequence of edits oldest-to-newest, matching `ItemIndex.resolve`. -/
def replayEdits (idx : Nat) : List Edit → Option Nat
  | [] => some idx
  | e :: rest =>
    match applyEdit idx e with
    | none => none
    | some next => replayEdits next rest

/-- Naive list splice model: `xs[0..<e.start] ++ inserted ++ xs[e.start + e.removed ..]`. -/
def spliceList {α : Type} (xs : List α) (start removed : Nat) (inserted : List α) : List α :=
  xs.take start ++ inserted ++ xs.drop (start + removed)

theorem applyEdit_before (idx : Nat) (e : Edit) (h : idx < e.start) :
    applyEdit idx e = some idx := by
  simp [applyEdit, h]

theorem applyEdit_inside (idx : Nat) (e : Edit)
    (hge : e.start ≤ idx) (hlt : idx < e.start + e.removed) :
    applyEdit idx e = none := by
  have hnotlt : ¬ idx < e.start := Nat.not_lt.mpr hge
  simp [applyEdit, hnotlt, hlt]

theorem applyEdit_after (idx : Nat) (e : Edit) (hge : e.start + e.removed ≤ idx) :
    applyEdit idx e = some (idx - e.removed + e.added) := by
  have h1 : ¬ idx < e.start := by omega
  have h2 : ¬ idx < e.start + e.removed := by omega
  simp [applyEdit, h1, h2]

/-- Core refinement theorem (prefix): an item strictly before `e.start` maps to the exact same
    element in `spliceList`. -/
theorem splice_preserves_before {α : Type} (xs inserted : List α) (e : Edit) (idx : Nat)
    (hidx : idx < e.start) (hbound : e.start ≤ xs.length) :
    (spliceList xs e.start e.removed inserted)[idx]? = xs[idx]? := by
  unfold spliceList
  have htakeLen : (xs.take e.start).length = e.start := by
    simp [List.length_take, Nat.min_eq_left hbound]
  have h1 : idx < (xs.take e.start ++ inserted).length := by
    simp [List.length_append, htakeLen]; omega
  rw [List.getElem?_append_left h1]
  have h2 : idx < (xs.take e.start).length := by omega
  rw [List.getElem?_append_left h2]
  rw [List.getElem?_take_of_lt hidx]

/-- Core refinement theorem (suffix): an item at or after `e.start + e.removed` maps via
    `applyEdit` to the exact same element in `spliceList`. -/
theorem splice_preserves_after {α : Type} (xs inserted : List α) (e : Edit) (idx : Nat)
    (hadded : inserted.length = e.added)
    (hstart : e.start + e.removed ≤ xs.length)
    (hge : e.start + e.removed ≤ idx) :
    (spliceList xs e.start e.removed inserted)[idx - e.removed + e.added]? = xs[idx]? := by
  unfold spliceList
  have htakeLen : (xs.take e.start).length = e.start := by
    rw [List.length_take]; omega
  have hpreLen : (xs.take e.start ++ inserted).length = e.start + e.added := by
    rw [List.length_append, htakeLen, hadded]
  have hgePre : (xs.take e.start ++ inserted).length ≤ idx - e.removed + e.added := by
    omega
  rw [List.getElem?_append_right hgePre]
  rw [List.getElem?_drop]
  have heq : e.start + e.removed + (idx - e.removed + e.added - (xs.take e.start ++ inserted).length) = idx := by
    omega
  rw [heq]

/-- An edit preserves strict ordering between any two surviving indices. -/
theorem applyEdit_monotone (i j i' j' : Nat) (e : Edit)
    (hij : i < j)
    (hi : applyEdit i e = some i')
    (hj : applyEdit j e = some j') :
    i' < j' := by
  unfold applyEdit at hi hj
  split at hi <;> split at hj
  · simp at hi hj; omega
  · split at hj
    · simp at hj
    · simp at hi hj; omega
  · split at hi
    · simp at hi
    · omega
  · split at hi <;> split at hj
    · simp at hi
    · simp at hi
    · simp at hj
    · simp at hi hj; omega

end AquaProofs.ItemIndex
