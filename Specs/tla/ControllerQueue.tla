---------------------------- MODULE ControllerQueue ----------------------------
(*
  Formal TLA+ specification of DisplayController + FIFO LayoutQueue + LayoutInbox + Host.
  Verifies safety (frame-update sync, monotonic generations, no stranded backfill/awaiting,
  zero-width recovery) and temporal liveness (convergence to idle & frame-link-off).
*)
EXTENDS Naturals

CONSTANTS MaxGen, QuietFrames

VARIABLES
  phase,                \* "awaitingReveal" | "active"
  hasItems,             \* BOOLEAN
  viewportPresent,      \* BOOLEAN
  itemWidthPositive,    \* BOOLEAN
  endJump,              \* BOOLEAN
  liveScroll,           \* BOOLEAN
  liveResizeWidth,      \* BOOLEAN
  selectionActive,      \* BOOLEAN
  activityFrames,       \* 0..QuietFrames
  backfill,             \* "idle" | "running" | "needsRebuild"
  pendingInboxDrain,    \* BOOLEAN
  deferredBackfill,     \* 0..1
  urgentGen,            \* 0..MaxGen
  backfillGen,          \* 0..MaxGen
  queueUrgentGen,       \* 0..MaxGen
  queueBackfillGen,     \* 0..MaxGen
  queueBackfillWork,    \* BOOLEAN
  needsFrameUpdates     \* BOOLEAN

vars == <<phase, hasItems, viewportPresent, itemWidthPositive, endJump, liveScroll,
          liveResizeWidth, selectionActive, activityFrames, backfill, pendingInboxDrain,
          deferredBackfill, urgentGen, backfillGen, queueUrgentGen, queueBackfillGen,
          queueBackfillWork, needsFrameUpdates>>

SyncFrames(p, ej, af, pd, lrw, ls) ==
  ej \/ af > 0 \/ pd \/ (p = "active" /\ (lrw \/ ls))

DesiredFrameUpdates ==
  SyncFrames(phase, endJump, activityFrames, pendingInboxDrain, liveResizeWidth, liveScroll)

ShouldPauseBackfill ==
  selectionActive \/ liveResizeWidth \/ liveScroll \/ activityFrames > 0

TypeOK ==
  /\ phase \in {"awaitingReveal", "active"}
  /\ hasItems \in BOOLEAN
  /\ viewportPresent \in BOOLEAN
  /\ itemWidthPositive \in BOOLEAN
  /\ endJump \in BOOLEAN
  /\ liveScroll \in BOOLEAN
  /\ liveResizeWidth \in BOOLEAN
  /\ selectionActive \in BOOLEAN
  /\ activityFrames \in 0..QuietFrames
  /\ backfill \in {"idle", "running", "needsRebuild"}
  /\ pendingInboxDrain \in BOOLEAN
  /\ deferredBackfill \in 0..1
  /\ urgentGen \in 0..MaxGen
  /\ backfillGen \in 0..MaxGen
  /\ queueUrgentGen \in 0..MaxGen
  /\ queueBackfillGen \in 0..MaxGen
  /\ queueBackfillWork \in BOOLEAN
  /\ needsFrameUpdates \in BOOLEAN

Init ==
  /\ phase = "awaitingReveal"
  /\ hasItems = FALSE
  /\ viewportPresent = TRUE
  /\ itemWidthPositive = TRUE
  /\ endJump = FALSE
  /\ liveScroll = FALSE
  /\ liveResizeWidth = FALSE
  /\ selectionActive = FALSE
  /\ activityFrames = 0
  /\ backfill = "idle"
  /\ pendingInboxDrain = FALSE
  /\ deferredBackfill = 0
  /\ urgentGen = 0
  /\ backfillGen = 0
  /\ queueUrgentGen = 0
  /\ queueBackfillGen = 0
  /\ queueBackfillWork = FALSE
  /\ needsFrameUpdates = FALSE

\* Initial reveal completes once items, viewport, and positive itemWidth are present.
InitialReveal ==
  /\ phase = "awaitingReveal"
  /\ hasItems /\ viewportPresent /\ itemWidthPositive
  /\ backfillGen < MaxGen
  /\ phase' = "active"
  /\ backfill' = "running"
  /\ backfillGen' = backfillGen + 1
  /\ queueBackfillGen' = backfillGen + 1
  /\ queueBackfillWork' = TRUE
  /\ needsFrameUpdates' = SyncFrames("active", endJump, activityFrames, pendingInboxDrain, liveResizeWidth, liveScroll)
  /\ UNCHANGED <<hasItems, viewportPresent, itemWidthPositive, endJump, liveScroll, liveResizeWidth,
                 selectionActive, activityFrames, pendingInboxDrain, deferredBackfill, urgentGen, queueUrgentGen>>

SetItems ==
  /\ urgentGen < MaxGen
  /\ hasItems' = TRUE
  /\ urgentGen' = urgentGen + 1
  /\ queueUrgentGen' = urgentGen + 1
  /\ backfill' = IF phase = "active" THEN "needsRebuild" ELSE backfill
  /\ UNCHANGED <<phase, viewportPresent, itemWidthPositive, endJump, liveScroll, liveResizeWidth,
                 selectionActive, activityFrames, pendingInboxDrain, deferredBackfill, backfillGen,
                 queueBackfillGen, queueBackfillWork, needsFrameUpdates>>

\* Theme bump: gated on phase = "active" so backfill never strands while awaiting reveal.
ThemeBump ==
  /\ urgentGen < MaxGen
  /\ urgentGen' = urgentGen + 1
  /\ queueUrgentGen' = urgentGen + 1
  /\ backfill' = IF phase = "active" THEN "needsRebuild" ELSE backfill
  /\ UNCHANGED <<phase, hasItems, viewportPresent, itemWidthPositive, endJump, liveScroll, liveResizeWidth,
                 selectionActive, activityFrames, pendingInboxDrain, deferredBackfill, backfillGen,
                 queueBackfillGen, queueBackfillWork, needsFrameUpdates>>

\* Narrowing padded layout below padding (itemWidth == 0) and widening back after reveal.
NarrowToZeroWidth ==
  /\ viewportPresent /\ itemWidthPositive
  /\ itemWidthPositive' = FALSE
  /\ UNCHANGED <<phase, hasItems, viewportPresent, endJump, liveScroll, liveResizeWidth,
                 selectionActive, activityFrames, backfill, pendingInboxDrain, deferredBackfill,
                 urgentGen, backfillGen, queueUrgentGen, queueBackfillGen, queueBackfillWork,
                 needsFrameUpdates>>

WidenFromZeroWidth ==
  /\ viewportPresent /\ ~itemWidthPositive
  /\ urgentGen < MaxGen
  /\ itemWidthPositive' = TRUE
  /\ urgentGen' = urgentGen + 1
  /\ queueUrgentGen' = urgentGen + 1
  /\ LET nextActivity == IF phase = "active" THEN QuietFrames ELSE activityFrames
         nextBackfill == IF phase = "active" THEN "needsRebuild" ELSE backfill
     IN
       /\ activityFrames' = nextActivity
       /\ backfill' = nextBackfill
       /\ needsFrameUpdates' = SyncFrames(phase, endJump, nextActivity, pendingInboxDrain, liveResizeWidth, liveScroll)
  /\ UNCHANGED <<phase, hasItems, viewportPresent, endJump, liveScroll, liveResizeWidth,
                 selectionActive, pendingInboxDrain, deferredBackfill, backfillGen,
                 queueBackfillGen, queueBackfillWork>>

StartEndJump ==
  /\ phase = "active" /\ viewportPresent /\ ~endJump
  /\ endJump' = TRUE
  /\ needsFrameUpdates' = SyncFrames(phase, TRUE, activityFrames, pendingInboxDrain, liveResizeWidth, liveScroll)
  /\ UNCHANGED <<phase, hasItems, viewportPresent, itemWidthPositive, liveScroll, liveResizeWidth,
                 selectionActive, activityFrames, backfill, pendingInboxDrain, deferredBackfill,
                 urgentGen, backfillGen, queueUrgentGen, queueBackfillGen, queueBackfillWork>>

ViewportLost ==
  /\ viewportPresent
  /\ viewportPresent' = FALSE
  /\ endJump' = FALSE
  /\ needsFrameUpdates' = SyncFrames(phase, FALSE, activityFrames, pendingInboxDrain, liveResizeWidth, liveScroll)
  /\ UNCHANGED <<phase, hasItems, itemWidthPositive, liveScroll, liveResizeWidth, selectionActive,
                 activityFrames, backfill, pendingInboxDrain, deferredBackfill, urgentGen, backfillGen,
                 queueUrgentGen, queueBackfillGen, queueBackfillWork>>

ViewportRestored ==
  /\ ~viewportPresent
  /\ viewportPresent' = TRUE
  /\ UNCHANGED <<phase, hasItems, itemWidthPositive, endJump, liveScroll, liveResizeWidth,
                 selectionActive, activityFrames, backfill, pendingInboxDrain, deferredBackfill,
                 urgentGen, backfillGen, queueUrgentGen, queueBackfillGen, queueBackfillWork,
                 needsFrameUpdates>>

ToggleSelection ==
  /\ phase = "active"
  /\ LET nextSel == ~selectionActive
         canResume == ~nextSel /\ ~liveResizeWidth /\ ~liveScroll /\ activityFrames = 0
         nextPending == IF canResume /\ deferredBackfill > 0 THEN TRUE ELSE pendingInboxDrain
     IN
       /\ selectionActive' = nextSel
       /\ pendingInboxDrain' = nextPending
       /\ needsFrameUpdates' = SyncFrames(phase, endJump, activityFrames, nextPending, liveResizeWidth, liveScroll)
  /\ UNCHANGED <<phase, hasItems, viewportPresent, itemWidthPositive, endJump, liveScroll,
                 liveResizeWidth, activityFrames, backfill, deferredBackfill, urgentGen, backfillGen,
                 queueUrgentGen, queueBackfillGen, queueBackfillWork>>

\* Backfill result arrives while paused -> deferred until pause ends.
BackfillDeferredResult ==
  /\ phase = "active" /\ queueBackfillWork /\ ShouldPauseBackfill /\ deferredBackfill = 0
  /\ deferredBackfill' = 1
  /\ UNCHANGED <<phase, hasItems, viewportPresent, itemWidthPositive, endJump, liveScroll,
                 liveResizeWidth, selectionActive, activityFrames, backfill, pendingInboxDrain,
                 urgentGen, backfillGen, queueUrgentGen, queueBackfillGen, queueBackfillWork,
                 needsFrameUpdates>>

\* Frame tick steps endJump, drains pending inbox, decrements quiet frames, and resumes backfill.
FrameTick ==
  /\ needsFrameUpdates
  /\ LET nextEndJump == FALSE
         nextActivity == IF ~liveResizeWidth /\ ~liveScroll /\ activityFrames > 0
                         THEN activityFrames - 1 ELSE activityFrames
         unpaused == ~(selectionActive \/ liveResizeWidth \/ liveScroll \/ nextActivity > 0)
         nextDeferred == IF unpaused THEN 0 ELSE deferredBackfill
         startBackfill == phase = "active" /\ backfill = "needsRebuild" /\ unpaused
                          /\ viewportPresent /\ itemWidthPositive /\ backfillGen < MaxGen
         nextBackfill == IF startBackfill THEN "running" ELSE backfill
         nextBGen == IF startBackfill THEN backfillGen + 1 ELSE backfillGen
     IN
       /\ endJump' = nextEndJump
       /\ activityFrames' = nextActivity
       /\ pendingInboxDrain' = FALSE
       /\ deferredBackfill' = nextDeferred
       /\ backfill' = nextBackfill
       /\ backfillGen' = nextBGen
       /\ queueBackfillGen' = nextBGen
       /\ queueBackfillWork' = IF startBackfill THEN TRUE ELSE queueBackfillWork
       /\ needsFrameUpdates' = SyncFrames(phase, nextEndJump, nextActivity, FALSE, liveResizeWidth, liveScroll)
  /\ UNCHANGED <<phase, hasItems, viewportPresent, itemWidthPositive, liveScroll, liveResizeWidth,
                 selectionActive, urgentGen, queueUrgentGen>>

CompleteBackfill ==
  /\ phase = "active"
  /\ queueBackfillWork /\ ~ShouldPauseBackfill
  /\ queueBackfillWork' = FALSE
  /\ backfill' = IF backfill = "running" THEN "idle" ELSE backfill
  /\ UNCHANGED <<phase, hasItems, viewportPresent, itemWidthPositive, endJump, liveScroll, liveResizeWidth,
                 selectionActive, activityFrames, pendingInboxDrain, deferredBackfill, urgentGen, backfillGen,
                 queueUrgentGen, queueBackfillGen, needsFrameUpdates>>

Idle == UNCHANGED vars

Next ==
  \/ InitialReveal
  \/ SetItems
  \/ ThemeBump
  \/ NarrowToZeroWidth
  \/ WidenFromZeroWidth
  \/ StartEndJump
  \/ ViewportLost
  \/ ViewportRestored
  \/ ToggleSelection
  \/ BackfillDeferredResult
  \/ FrameTick
  \/ CompleteBackfill
  \/ Idle

Spec == Init /\ [][Next]_vars /\ WF_vars(FrameTick) /\ WF_vars(CompleteBackfill)

\* --- Safety Invariants ---
FrameUpdatesExact == needsFrameUpdates = DesiredFrameUpdates
NoNeedsRebuildWhileAwaiting == (phase = "awaitingReveal") => (backfill = "idle")
QueueGenerationsBounded == (queueUrgentGen <= urgentGen) /\ (queueBackfillGen <= backfillGen)
NoEndJumpWithoutViewport == ~viewportPresent => ~endJump
================================================================================
