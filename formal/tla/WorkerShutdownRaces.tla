----------------------- MODULE WorkerShutdownRaces -----------------------
(*
 * Formal TLA+ specification of `pkg/temporal.worker/worker.blood` and
 * `pkg/temporal.worker/worker_activity.blood` shutdown and cancellation races.
 *
 * Models:
 *   - `ShutdownHandle.shutdown()` racing with `ActivityTask.Start` and
 *     `ActivityTask.Cancel`.
 *   - `graceful_shutdown_period_ms == 0` (immediate cancel) vs `> 0` (grace).
 *   - `Core.poll_activity_task` returning `PollShutdown` before or after
 *     in-flight activities finish.
 *   - `Core.finalize_worker_shutdown` gated on BOTH `pollDone` AND zero
 *     active activities.
 *)
EXTENDS Naturals

CONSTANTS
    HasGracePeriod \* BOOLEAN: TRUE => grace_ms > 0, FALSE => grace_ms == 0

VARIABLES
    pollDone,          \* BOOLEAN: PollShutdown observed
    shuttingDown,      \* BOOLEAN: WorkerShutdown received by coordinator
    graceExpired,      \* BOOLEAN: GraceExpired fired (or immediate when ~HasGracePeriod)
    actState,          \* "None" | "Running" | "Finished"
    actNotifiedShut,   \* BOOLEAN: activity received notify_worker_shutdown()
    actCanceled,       \* BOOLEAN: activity canceled (server Cancel or GraceExpired)
    completionsSent,   \* 0..1: exact completion count for the activity
    finalized          \* BOOLEAN: Core.finalize_worker_shutdown invoked

vars == <<
    pollDone, shuttingDown, graceExpired,
    actState, actNotifiedShut, actCanceled,
    completionsSent, finalized
>>

Init ==
    /\ pollDone = FALSE
    /\ shuttingDown = FALSE
    /\ graceExpired = FALSE
    /\ actState = "None"
    /\ actNotifiedShut = FALSE
    /\ actCanceled = FALSE
    /\ completionsSent = 0
    /\ finalized = FALSE

\* Poll delivers ActivityTask.Start (may race with shuttingDown / graceExpired).
PollStartActivity ==
    /\ ~pollDone /\ actState = "None" /\ ~finalized
    /\ actState' = "Running"
    /\ actNotifiedShut' = shuttingDown
    /\ actCanceled' = graceExpired
    /\ UNCHANGED <<pollDone, shuttingDown, graceExpired, completionsSent, finalized>>

\* Poll delivers ActivityTask.Cancel (may race with GraceExpired or Finish).
PollCancelActivity ==
    /\ ~pollDone /\ actState = "Running" /\ ~finalized
    /\ actCanceled' = TRUE
    /\ UNCHANGED <<pollDone, shuttingDown, graceExpired, actState, actNotifiedShut,
                   completionsSent, finalized>>

\* ShutdownHandle.shutdown() delivers WorkerShutdown to coordinator.
TriggerShutdown ==
    /\ ~shuttingDown /\ ~finalized
    /\ shuttingDown' = TRUE
    /\ actNotifiedShut' = IF actState = "Running" THEN TRUE ELSE actNotifiedShut
    /\ IF ~HasGracePeriod THEN
           /\ graceExpired' = TRUE
           /\ actCanceled' = IF actState = "Running" THEN TRUE ELSE actCanceled
       ELSE
           /\ graceExpired' = FALSE
           /\ actCanceled' = actCanceled
    /\ UNCHANGED <<pollDone, actState, completionsSent, finalized>>

\* Grace timer expires (only when HasGracePeriod /\ shuttingDown /\ ~graceExpired).
ExpireGrace ==
    /\ HasGracePeriod /\ shuttingDown /\ ~graceExpired /\ ~finalized
    /\ graceExpired' = TRUE
    /\ actCanceled' = IF actState = "Running" THEN TRUE ELSE actCanceled
    /\ UNCHANGED <<pollDone, shuttingDown, actState, actNotifiedShut,
                   completionsSent, finalized>>

\* In-flight activity finishes and sends exactly one completion.
ActivityFinish ==
    /\ actState = "Running"
    /\ actState' = "Finished"
    /\ completionsSent' = completionsSent + 1
    /\ UNCHANGED <<pollDone, shuttingDown, graceExpired, actNotifiedShut, actCanceled, finalized>>

\* Core poll_activity_task returns PollShutdown (after shutdown initiated).
PollShutdown ==
    /\ shuttingDown /\ ~pollDone
    /\ pollDone' = TRUE
    /\ UNCHANGED <<shuttingDown, graceExpired, actState, actNotifiedShut, actCanceled,
                   completionsSent, finalized>>

\* Core.finalize_worker_shutdown runs only after pollDone /\ actState /= "Running".
FinalizeShutdown ==
    /\ pollDone /\ actState /= "Running" /\ ~finalized
    /\ finalized' = TRUE
    /\ UNCHANGED <<pollDone, shuttingDown, graceExpired, actState, actNotifiedShut,
                   actCanceled, completionsSent>>

\* Explicit terminal stuttering once worker shutdown has finalized.
StutterFinalized ==
    /\ finalized
    /\ UNCHANGED vars

Next ==
    \/ PollStartActivity
    \/ PollCancelActivity
    \/ TriggerShutdown
    \/ ExpireGrace
    \/ ActivityFinish
    \/ PollShutdown
    \/ FinalizeShutdown
    \/ StutterFinalized

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

\* ---------------------------------------------------------------------------
\* Safety & Liveness Properties
\* ---------------------------------------------------------------------------

NoFinalizeWhileActive ==
    finalized => (pollDone /\ actState /= "Running")

NoDoubleCompletion ==
    completionsSent <= 1

LateActivityInheritsShutdown ==
    (actState = "Running" /\ shuttingDown) => actNotifiedShut

GraceExpiredCancelsRunning ==
    (actState = "Running" /\ graceExpired) => actCanceled

ZeroGraceImmediatelyCancels ==
    (~HasGracePeriod /\ shuttingDown) => graceExpired

SafetyInvariant ==
    /\ NoFinalizeWhileActive
    /\ NoDoubleCompletion
    /\ LateActivityInheritsShutdown
    /\ GraceExpiredCancelsRunning
    /\ ZeroGraceImmediatelyCancels

EventuallyFinalized ==
    <>(finalized)

=============================================================================
