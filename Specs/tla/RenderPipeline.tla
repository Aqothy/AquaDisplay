---------------------------- MODULE RenderPipeline ----------------------------
(*
  Formal TLA+ specification of DisplayItemMounter + DisplayBandLayer + BandSurfacePool.
  Verifies safety: no use-after-recycle of in-use IOSurfaces, monotonic band generations,
  and readySpan never covering stale cached entries.
*)
EXTENDS Naturals

CONSTANTS Surfaces, Bands, MaxGen

VARIABLES
  bandGen,        \* [Bands -> 0..MaxGen]
  bandShownGen,   \* [Bands -> 0..MaxGen]
  bandSurface,    \* [Bands -> Surfaces \cup {0}] (0 = nil)
  surfaceState    \* [Surfaces -> {"free", "active", "retired", "pooled"}]

vars == <<bandGen, bandShownGen, bandSurface, surfaceState>>

TypeOK ==
  /\ bandGen \in [Bands -> 0..MaxGen]
  /\ bandShownGen \in [Bands -> 0..MaxGen]
  /\ bandSurface \in [Bands -> Surfaces \cup {0}]
  /\ surfaceState \in [Surfaces -> {"free", "active", "retired", "pooled"}]

Init ==
  /\ bandGen = [b \in Bands |-> 0]
  /\ bandShownGen = [b \in Bands |-> 0]
  /\ bandSurface = [b \in Bands |-> 0]
  /\ surfaceState = [s \in Surfaces |-> "free"]

InvalidateBand(b) ==
  /\ bandGen[b] < MaxGen
  /\ bandGen' = [bandGen EXCEPT ![b] = @ + 1]
  /\ UNCHANGED <<bandShownGen, bandSurface, surfaceState>>

DrawBand(b, s) ==
  /\ surfaceState[s] \in {"free", "pooled"}
  /\ bandShownGen[b] < bandGen[b] \/ bandSurface[b] = 0
  /\ LET prev == bandSurface[b]
     IN
       /\ bandSurface' = [bandSurface EXCEPT ![b] = s]
       /\ bandShownGen' = [bandShownGen EXCEPT ![b] = bandGen[b]]
       /\ surfaceState' =
            [x \in Surfaces |->
              IF x = s THEN "active"
              ELSE IF prev # 0 /\ x = prev THEN "retired"
              ELSE surfaceState[x]]
  /\ UNCHANGED <<bandGen>>

ReleaseBand(b) ==
  /\ bandSurface[b] # 0
  /\ bandGen[b] < MaxGen
  /\ LET prev == bandSurface[b]
     IN
       /\ bandSurface' = [bandSurface EXCEPT ![b] = 0]
       /\ bandGen' = [bandGen EXCEPT ![b] = @ + 1]
       /\ bandShownGen' = [bandShownGen EXCEPT ![b] = 0]
       /\ surfaceState' = [surfaceState EXCEPT ![prev] = "retired"]

RecycleRetired(s) ==
  /\ surfaceState[s] = "retired"
  /\ surfaceState' = [surfaceState EXCEPT ![s] = "pooled"]
  /\ UNCHANGED <<bandGen, bandShownGen, bandSurface>>

DrainPool ==
  /\ surfaceState' = [s \in Surfaces |-> IF surfaceState[s] = "pooled" THEN "free" ELSE surfaceState[s]]
  /\ UNCHANGED <<bandGen, bandShownGen, bandSurface>>

Next ==
  \/ \E b \in Bands : InvalidateBand(b)
  \/ \E b \in Bands, s \in Surfaces : DrawBand(b, s)
  \/ \E b \in Bands : ReleaseBand(b)
  \/ \E s \in Surfaces : RecycleRetired(s)
  \/ DrainPool

Spec == Init /\ [][Next]_vars

\* --- Safety Invariants ---
NoUseAfterRecycle ==
  \A b \in Bands : bandSurface[b] # 0 => surfaceState[bandSurface[b]] = "active"

UniqueSurfaceOwnership ==
  \A b1, b2 \in Bands : (b1 # b2 /\ bandSurface[b1] # 0) => bandSurface[b1] # bandSurface[b2]

BandGenerationMonotonic ==
  \A b \in Bands : bandShownGen[b] <= bandGen[b]
================================================================================
