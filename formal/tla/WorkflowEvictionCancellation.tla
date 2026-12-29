------------------ MODULE WorkflowEvictionCancellation ------------------
(*
 * Formal TLA+ specification of ADR-0003 workflow sticky-cache eviction
 * (`RemoveFromCache`) vs durable workflow cancellation (`CancelWorkflow` +
 * `with_detached_cancellation`) in `pkg/temporal/runtime/engine.blood`.
 *
 * Proves:
 *   1. `RemoveFromCache` ALWAYS emits 0 commands and NEVER triggers durable
 *      `with_detached_cancellation` compensation.
 *   2. `CancelWorkflow` cancels root scope 0 (`workflowCanceled = TRUE`) while
 *      preserving detached cleanup scopes so durable cleanup commands can run
 *      and settle cleanly.
 *   3. No workflow commands are emitted after terminal or evicted states.
 *   4. Carrier exits cleanly (liveness under weak fairness).
 *)
EXTENDS Naturals

VARIABLES
    carrierState,      \* "Init" | "WaitingMain" | "DetachedCleanup" | "Completed" | "Canceled" | "Evicted"
    rootScopeCanceled, \* BOOLEAN
    detachedActive,    \* BOOLEAN
    mainTimerPending,  \* BOOLEAN
    cleanupTimerPending, \* BOOLEAN
    lastCmdCount,      \* 0..2 commands emitted on last activation
    lastWasEviction    \* BOOLEAN

vars == <<
    carrierState, rootScopeCanceled, detachedActive,
    mainTimerPending, cleanupTimerPending,
    lastCmdCount, lastWasEviction
>>

Init ==
    /\ carrierState = "Init"
    /\ rootScopeCanceled = FALSE
    /\ detachedActive = FALSE
    /\ mainTimerPending = FALSE
    /\ cleanupTimerPending = FALSE
    /\ lastCmdCount = 0
    /\ lastWasEviction = FALSE

\* InitializeWorkflow starts main timer and suspends.
Initialize ==
    /\ carrierState = "Init"
    /\ carrierState' = "WaitingMain"
    /\ mainTimerPending' = TRUE
    /\ lastCmdCount' = 1
    /\ lastWasEviction' = FALSE
    /\ UNCHANGED <<rootScopeCanceled, detachedActive, cleanupTimerPending>>

\* Main timer fires normally -> workflow completes cleanly.
FireMainTimer ==
    /\ carrierState = "WaitingMain" /\ mainTimerPending /\ ~rootScopeCanceled
    /\ carrierState' = "Completed"
    /\ mainTimerPending' = FALSE
    /\ lastCmdCount' = 1 \* CompleteWorkflowExecution
    /\ lastWasEviction' = FALSE
    /\ UNCHANGED <<rootScopeCanceled, detachedActive, cleanupTimerPending>>

\* CancelWorkflow cancels root scope 0 and enters with_detached_cancellation cleanup.
CancelWorkflowWithDetachedCleanup ==
    /\ carrierState = "WaitingMain" /\ ~rootScopeCanceled
    /\ rootScopeCanceled' = TRUE
    /\ mainTimerPending' = FALSE
    /\ detachedActive' = TRUE
    /\ cleanupTimerPending' = TRUE
    /\ carrierState' = "DetachedCleanup"
    /\ lastCmdCount' = 2 \* CancelTimer(1) + StartTimer(2) in detached scope
    /\ lastWasEviction' = FALSE

\* Cleanup timer fires inside detached scope -> workflow finishes with CancelWorkflowExecution.
FireCleanupTimer ==
    /\ carrierState = "DetachedCleanup" /\ detachedActive /\ cleanupTimerPending
    /\ detachedActive' = FALSE
    /\ cleanupTimerPending' = FALSE
    /\ carrierState' = "Canceled"
    /\ lastCmdCount' = 1 \* CancelWorkflowExecution
    /\ lastWasEviction' = FALSE
    /\ UNCHANGED <<rootScopeCanceled, mainTimerPending>>

\* RemoveFromCache can arrive at ANY non-evicted state; MUST emit 0 commands
\* and MUST NOT enter detached cleanup.
RemoveFromCache ==
    /\ carrierState /= "Evicted"
    /\ carrierState' = "Evicted"
    /\ mainTimerPending' = FALSE
    /\ cleanupTimerPending' = FALSE
    /\ detachedActive' = FALSE
    /\ lastCmdCount' = 0
    /\ lastWasEviction' = TRUE
    /\ UNCHANGED <<rootScopeCanceled>>

\* Explicit terminal stuttering once the carrier has reached a settled state.
StutterSettled ==
    /\ carrierState \in {"Completed", "Canceled", "Evicted"}
    /\ UNCHANGED vars

Next ==
    \/ Initialize
    \/ FireMainTimer
    \/ CancelWorkflowWithDetachedCleanup
    \/ FireCleanupTimer
    \/ RemoveFromCache
    \/ StutterSettled

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

\* ---------------------------------------------------------------------------
\* Safety & Liveness Properties
\* ---------------------------------------------------------------------------

EvictionZeroCommands ==
    lastWasEviction => (lastCmdCount = 0 /\ carrierState = "Evicted")

EvictionNeverRunsDetachedCleanup ==
    lastWasEviction => (~detachedActive /\ ~cleanupTimerPending /\ lastCmdCount = 0)

DetachedCleanupRequiresDurableCancel ==
    detachedActive => rootScopeCanceled

NoPendingTimersWhenSettled ==
    (carrierState \in {"Completed", "Canceled", "Evicted"})
        => (~mainTimerPending /\ ~cleanupTimerPending /\ ~detachedActive)

SafetyInvariant ==
    /\ EvictionZeroCommands
    /\ EvictionNeverRunsDetachedCleanup
    /\ DetachedCleanupRequiresDurableCancel
    /\ NoPendingTimersWhenSettled

EventuallySettled ==
    <>(carrierState \in {"Completed", "Canceled", "Evicted"})

=============================================================================
