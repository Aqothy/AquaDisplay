/-
  Machine-checked proofs for `LayoutQueue` generation gating and FIFO mailbox monotonicity.
  Mirrors `Sources/AquaDisplay/Controller/LayoutQueue.swift`.
-/

namespace AquaProofs.QueueGenerations

structure QueueState where
  urgentGen : Nat
  backfillGen : Nat
  urgentJobs : List String
  backfillJobs : List String
  deriving Repr, DecidableEq

def submitUrgent (s : QueueState) (jobs : List String) (gen : Nat) : QueueState :=
  if gen < s.urgentGen then
    s
  else if gen > s.urgentGen then
    { s with urgentGen := gen, urgentJobs := jobs }
  else
    { s with urgentJobs := s.urgentJobs ++ jobs }

def setBackfill (s : QueueState) (jobs : List String) (gen : Nat) : QueueState :=
  if gen < s.backfillGen then
    s
  else
    { s with backfillGen := gen, backfillJobs := jobs }

def cancelAll (s : QueueState) (uGen bGen : Nat) : QueueState :=
  setBackfill (submitUrgent s [] uGen) [] bGen

/-- Any stale urgent submission (`gen < urgentGen`) is a complete no-op. -/
theorem stale_urgent_ignored (s : QueueState) (jobs : List String) (gen : Nat)
    (hstale : gen < s.urgentGen) :
    submitUrgent s jobs gen = s := by
  simp [submitUrgent, hstale]

/-- Any stale backfill submission (`gen < backfillGen`) is a complete no-op. -/
theorem stale_backfill_ignored (s : QueueState) (jobs : List String) (gen : Nat)
    (hstale : gen < s.backfillGen) :
    setBackfill s jobs gen = s := by
  simp [setBackfill, hstale]

/-- A stale cancelAll (from an earlier detach) can never clobber newer urgent or backfill work. -/
theorem stale_cancel_preserves_newer_work (s : QueueState) (uGen bGen : Nat)
    (hu : uGen < s.urgentGen) (hb : bGen < s.backfillGen) :
    cancelAll s uGen bGen = s := by
  simp [cancelAll, submitUrgent, setBackfill, hu, hb]

/-- Generations never decrease under any urgent, backfill, or cancel operation. -/
theorem urgentGen_monotone (s : QueueState) (jobs : List String) (gen : Nat) :
    s.urgentGen ≤ (submitUrgent s jobs gen).urgentGen := by
  unfold submitUrgent
  split
  · exact Nat.le_refl _
  · split
    · simp
      omega
    · exact Nat.le_refl _

theorem backfillGen_monotone (s : QueueState) (jobs : List String) (gen : Nat) :
    s.backfillGen ≤ (setBackfill s jobs gen).backfillGen := by
  unfold setBackfill
  split
  · exact Nat.le_refl _
  · simp
    omega

/-- Under a strict FIFO mailbox, a prefetch merged at the current `urgentGen` immediately after
    a generation bump always appends rather than being dropped or overwriting. -/
theorem fifo_prefetch_after_replace (s : QueueState) (scheduled prefetched : List String)
    (gen : Nat) (hnew : gen > s.urgentGen) :
    let s1 := submitUrgent s scheduled gen
    let s2 := submitUrgent s1 prefetched gen
    s2.urgentJobs = scheduled ++ prefetched ∧ s2.urgentGen = gen := by
  have hnotlt : ¬ gen < s.urgentGen := by omega
  simp [submitUrgent, hnotlt, hnew]

end AquaProofs.QueueGenerations
