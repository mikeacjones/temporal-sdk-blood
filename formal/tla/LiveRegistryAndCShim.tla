---------------------- MODULE LiveRegistryAndCShim ----------------------
(*
 * Formal TLA+ specification of `pkg/temporal.core/live/registry.blood`,
 * `pkg/temporal.core/live/layer.blood`, and the C shim refcount/callback
 * lifecycle in `pkg/temporal.core/native/c_shim/temporal_blood_bridge.c`.
 *
 * Models:
 *   - LiveRegistry entries (1 runtime, 2 clients, 1 worker, 1 ephemeral server)
 *     with separate `external_refs` and `internal_refs`.
 *   - Early parent `RuntimeHandle` close while child `ClientHandle`,
 *     `WorkerHandle`, `EphemeralServerHandle`, or in-flight operations exist.
 *   - Overlapping `replace_client` and `finalize_worker_shutdown`.
 *   - C-shim atomic handle refcounts (including worker's retained runtime ref),
 *     async callback delivery vs scope cancellation (`abandon_callback_channel`
 *     drain), and detached pthread offload handoff (`cRtOffloadPending`) when
 *     a Tokio callback drops the final `TemporalBloodRuntime` ref.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxOps \* Bound on in-flight operations per handle (e.g., 1 or 2)

VARIABLES
    \* LiveRegistry state
    rtPresent, rtExt, rtInt,
    c1Present, c1Ext, c1Int,
    c2Present, c2Ext, c2Int,
    wPresent, wExt, wInt, wClient, \* wClient \in {0, 1, 2}
    srvPresent, srvExt,

    \* In-flight operations tracked by LiveRegistry
    inFlightReplaceC2,     \* 0..1: replace_client(w, c2) in flight
    inFlightFinalize,      \* 0..1: finalize_worker_shutdown(w) in flight
    inFlightWorkerOp,      \* 0..MaxOps: poll/validate ops on w
    inFlightClientOp,      \* 0..MaxOps: rpc_call ops on c1

    \* C-shim atomic refcounts and callback channel abandonment model
    cRtRefs,               \* Atomic refs on TemporalBloodRuntime
    cCbInFlight,           \* Pending Tokio callback holding a retained rt ref
    cCbCancelled,          \* Scope cancelled before callback delivered
    cRtOffloadPending,     \* 0..1: final runtime drop offloaded to detached pthread
    cRtFreedCount,         \* Number of times temporal_core_runtime_free called
    cClient1FreedCount,
    cClient2FreedCount,
    cWorkerFreedCount,
    cServerFreedCount

vars == <<
    rtPresent, rtExt, rtInt,
    c1Present, c1Ext, c1Int,
    c2Present, c2Ext, c2Int,
    wPresent, wExt, wInt, wClient,
    srvPresent, srvExt,
    inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
    cRtRefs, cCbInFlight, cCbCancelled,
    cRtOffloadPending, cRtFreedCount,
    cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount
>>

Init ==
    /\ rtPresent = TRUE /\ rtExt = 1 /\ rtInt = 0
    /\ c1Present = FALSE /\ c1Ext = 0 /\ c1Int = 0
    /\ c2Present = FALSE /\ c2Ext = 0 /\ c2Int = 0
    /\ wPresent = FALSE /\ wExt = 0 /\ wInt = 0 /\ wClient = 0
    /\ srvPresent = FALSE /\ srvExt = 0
    /\ inFlightReplaceC2 = 0 /\ inFlightFinalize = 0
    /\ inFlightWorkerOp = 0 /\ inFlightClientOp = 0
    /\ cRtRefs = 1 /\ cCbInFlight = 0 /\ cCbCancelled = FALSE
    /\ cRtOffloadPending = 0 /\ cRtFreedCount = 0
    /\ cClient1FreedCount = 0 /\ cClient2FreedCount = 0
    /\ cWorkerFreedCount = 0 /\ cServerFreedCount = 0

\* Helper: release `workerRtDec` (0 or 1) native runtime ref from a freed worker,
\* plus `c1Dec` internal refs from client 1 and `c2Dec` internal refs from client 2,
\* cascading to runtime destruction if `rtExt = 0 /\ newRtInt = 0` while preserving
\* any callback-held native runtime references (`cCbInFlight`).
ReleaseClientsCascade(workerRtDec, c1Dec, c2Dec) ==
    LET newC1Int == c1Int - c1Dec
        c1Dies == c1Present /\ c1Dec > 0 /\ c1Ext = 0 /\ newC1Int = 0
        newC2Int == c2Int - c2Dec
        c2Dies == c2Present /\ c2Dec > 0 /\ c2Ext = 0 /\ newC2Int = 0
        freedClients == (IF c1Dies THEN 1 ELSE 0) + (IF c2Dies THEN 1 ELSE 0)
        newRtInt == rtInt - freedClients
        afterChildCRt == cRtRefs - workerRtDec - freedClients
        rtDies == rtPresent /\ freedClients > 0 /\ rtExt = 0 /\ newRtInt = 0
    IN
    /\ c1Present' = IF c1Dies THEN FALSE ELSE c1Present
    /\ c1Int' = IF c1Dies THEN 0 ELSE newC1Int
    /\ cClient1FreedCount' = IF c1Dies THEN cClient1FreedCount + 1 ELSE cClient1FreedCount
    /\ c2Present' = IF c2Dies THEN FALSE ELSE c2Present
    /\ c2Int' = IF c2Dies THEN 0 ELSE newC2Int
    /\ cClient2FreedCount' = IF c2Dies THEN cClient2FreedCount + 1 ELSE cClient2FreedCount
    /\ rtPresent' = IF rtDies THEN FALSE ELSE rtPresent
    /\ rtInt' = IF rtDies THEN 0 ELSE newRtInt
    /\ cRtRefs' = IF rtDies THEN afterChildCRt - 1 ELSE afterChildCRt
    /\ cRtFreedCount' = IF rtDies /\ afterChildCRt = 1 THEN cRtFreedCount + 1 ELSE cRtFreedCount

\* 1. Create Client 1 from live Runtime
ConnectClient1 ==
    /\ rtPresent /\ rtExt > 0 /\ ~c1Present /\ cClient1FreedCount = 0
    /\ rtInt' = rtInt + 1
    /\ c1Present' = TRUE /\ c1Ext' = 1 /\ c1Int' = 0
    /\ cRtRefs' = cRtRefs + 1
    /\ UNCHANGED <<rtPresent, rtExt, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 2. Create Client 2 from live Runtime
ConnectClient2 ==
    /\ rtPresent /\ rtExt > 0 /\ ~c2Present /\ cClient2FreedCount = 0
    /\ rtInt' = rtInt + 1
    /\ c2Present' = TRUE /\ c2Ext' = 1 /\ c2Int' = 0
    /\ cRtRefs' = cRtRefs + 1
    /\ UNCHANGED <<rtPresent, rtExt, c1Present, c1Ext, c1Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 3. Create Worker on Client 1 (C shim also retains a TemporalBloodRuntime ref)
CreateWorker ==
    /\ c1Present /\ c1Ext > 0 /\ ~wPresent /\ cWorkerFreedCount = 0
    /\ c1Int' = c1Int + 1
    /\ wPresent' = TRUE /\ wExt' = 1 /\ wInt' = 0 /\ wClient' = 1
    /\ cRtRefs' = cRtRefs + 1
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c2Present, c2Ext, c2Int,
                   srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 4. Start EphemeralServer on live Runtime
StartServer ==
    /\ rtPresent /\ rtExt > 0 /\ ~srvPresent /\ cServerFreedCount = 0
    /\ rtInt' = rtInt + 1
    /\ srvPresent' = TRUE /\ srvExt' = 1
    /\ cRtRefs' = cRtRefs + 1
    /\ UNCHANGED <<rtPresent, rtExt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 5. Shutdown EphemeralServer (releases server_raw and parent runtime internal_ref)
ShutdownServer ==
    /\ srvPresent /\ srvExt = 1
    /\ srvPresent' = FALSE /\ srvExt' = 0
    /\ cServerFreedCount' = cServerFreedCount + 1
    /\ LET newInt == rtInt - 1
           newCRt == cRtRefs - 1 IN
       IF rtExt = 0 /\ newInt = 0 THEN
           /\ rtPresent' = FALSE /\ rtInt' = 0
           /\ cRtRefs' = newCRt - 1
           /\ cRtFreedCount' = IF newCRt = 1 THEN cRtFreedCount + 1 ELSE cRtFreedCount
       ELSE
           /\ rtPresent' = rtPresent /\ rtInt' = newInt
           /\ cRtRefs' = newCRt
           /\ cRtFreedCount' = cRtFreedCount
    /\ UNCHANGED <<rtExt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount>>

\* 6. Early or late parent RuntimeHandle shutdown
ShutdownRuntime ==
    /\ rtPresent /\ rtExt > 0
    /\ rtExt' = rtExt - 1
    /\ IF rtExt - 1 = 0 /\ rtInt = 0 THEN
           /\ rtPresent' = FALSE
           /\ cRtRefs' = cRtRefs - 1
           /\ cRtFreedCount' = IF cRtRefs = 1 THEN cRtFreedCount + 1 ELSE cRtFreedCount
       ELSE
           /\ rtPresent' = TRUE
           /\ cRtRefs' = cRtRefs
           /\ cRtFreedCount' = cRtFreedCount
    /\ UNCHANGED <<rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 7. Close Client 1 external ref
CloseClient1 ==
    /\ c1Present /\ c1Ext > 0
    /\ c1Ext' = c1Ext - 1
    /\ IF c1Ext - 1 = 0 /\ c1Int = 0 THEN
           /\ c1Present' = FALSE
           /\ cClient1FreedCount' = cClient1FreedCount + 1
           /\ LET newInt == rtInt - 1
                  newCRt == cRtRefs - 1 IN
              IF rtExt = 0 /\ newInt = 0 THEN
                  /\ rtPresent' = FALSE /\ rtInt' = 0
                  /\ cRtRefs' = newCRt - 1
                  /\ cRtFreedCount' = IF newCRt = 1 THEN cRtFreedCount + 1 ELSE cRtFreedCount
              ELSE
                  /\ rtPresent' = rtPresent /\ rtInt' = newInt
                  /\ cRtRefs' = newCRt
                  /\ cRtFreedCount' = cRtFreedCount
       ELSE
           /\ c1Present' = TRUE
           /\ cClient1FreedCount' = cClient1FreedCount
           /\ UNCHANGED <<rtPresent, rtInt, cRtRefs, cRtFreedCount>>
    /\ UNCHANGED <<rtExt, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending,
                   cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 8. Close Client 2 external ref
CloseClient2 ==
    /\ c2Present /\ c2Ext > 0
    /\ c2Ext' = c2Ext - 1
    /\ IF c2Ext - 1 = 0 /\ c2Int = 0 THEN
           /\ c2Present' = FALSE
           /\ cClient2FreedCount' = cClient2FreedCount + 1
           /\ LET newInt == rtInt - 1
                  newCRt == cRtRefs - 1 IN
              IF rtExt = 0 /\ newInt = 0 THEN
                  /\ rtPresent' = FALSE /\ rtInt' = 0
                  /\ cRtRefs' = newCRt - 1
                  /\ cRtFreedCount' = IF newCRt = 1 THEN cRtFreedCount + 1 ELSE cRtFreedCount
              ELSE
                  /\ rtPresent' = rtPresent /\ rtInt' = newInt
                  /\ cRtRefs' = newCRt
                  /\ cRtFreedCount' = cRtFreedCount
       ELSE
           /\ c2Present' = TRUE
           /\ cClient2FreedCount' = cClient2FreedCount
           /\ UNCHANGED <<rtPresent, rtInt, cRtRefs, cRtFreedCount>>
    /\ UNCHANGED <<rtExt, c1Present, c1Ext, c1Int, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending,
                   cClient1FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 9a. Begin in-flight client op (rpc_call on Client 1)
BeginClientOp ==
    /\ c1Present /\ c1Ext > 0 /\ inFlightClientOp < MaxOps
    /\ c1Int' = c1Int + 1
    /\ inFlightClientOp' = inFlightClientOp + 1
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp,
                   cRtRefs, cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 9b. Finish in-flight client op on Client 1
FinishClientOp ==
    /\ inFlightClientOp > 0
    /\ inFlightClientOp' = inFlightClientOp - 1
    /\ ReleaseClientsCascade(0, 1, 0)
    /\ UNCHANGED <<rtExt, c1Ext, c2Ext, wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending,
                   cWorkerFreedCount, cServerFreedCount>>

\* 9c. Begin in-flight worker op (poll/validate)
BeginWorkerOp ==
    /\ wPresent /\ wExt > 0 /\ inFlightWorkerOp < MaxOps
    /\ wInt' = wInt + 1
    /\ inFlightWorkerOp' = inFlightWorkerOp + 1
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightClientOp,
                   cRtRefs, cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 10. Begin replace_client(worker, client2)
BeginReplaceClient ==
    /\ wPresent /\ wExt > 0 /\ wClient = 1
    /\ c2Present /\ c2Ext > 0 /\ inFlightReplaceC2 = 0
    /\ wInt' = wInt + 1
    /\ c2Int' = c2Int + 1
    /\ inFlightReplaceC2' = 1
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext,
                   wPresent, wExt, wClient, srvPresent, srvExt,
                   inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cRtRefs, cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 11. Begin finalize_worker_shutdown(worker)
BeginFinalizeWorker ==
    /\ wPresent /\ wExt > 0 /\ inFlightFinalize = 0
    /\ wExt' = wExt - 1
    /\ wInt' = IF wExt = 1 THEN wInt + 1 ELSE wInt
    /\ inFlightFinalize' = IF wExt = 1 THEN 1 ELSE 0
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightWorkerOp, inFlightClientOp,
                   cRtRefs, cCbInFlight, cCbCancelled, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 12. C-shim async callback spawned on Tokio (retains TemporalBloodRuntime ref)
SpawnTokioCallback ==
    /\ rtPresent /\ rtExt > 0 /\ cCbInFlight = 0
    /\ cCbInFlight' = 1
    /\ cCbCancelled' = FALSE
    /\ cRtRefs' = cRtRefs + 1
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 13. Caller scope cancels while Tokio callback is in flight
CancelTokioCallback ==
    /\ cCbInFlight = 1 /\ ~cCbCancelled
    /\ cCbCancelled' = TRUE
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cRtRefs, cCbInFlight, cRtOffloadPending, cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 14a. Tokio callback finishes; if it drops the final cRtRefs, it hands off
\*      final runtime destruction to a detached pthread (`cRtOffloadPending' = 1`)
\*      rather than freeing synchronously on the Tokio worker thread.
CompleteTokioCallback ==
    /\ cCbInFlight = 1
    /\ cCbInFlight' = 0
    /\ cCbCancelled' = FALSE
    /\ cRtRefs' = cRtRefs - 1
    /\ cRtOffloadPending' = IF cRtRefs = 1 THEN 1 ELSE cRtOffloadPending
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cRtFreedCount,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 14b. Detached pthread completes offloaded final runtime drop.
CompleteDetachedRuntimeDrop ==
    /\ cRtOffloadPending = 1
    /\ cRtOffloadPending' = 0
    /\ cRtFreedCount' = cRtFreedCount + 1
    /\ UNCHANGED <<rtPresent, rtExt, rtInt, c1Present, c1Ext, c1Int, c2Present, c2Ext, c2Int,
                   wPresent, wExt, wInt, wClient, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cRtRefs, cCbInFlight, cCbCancelled,
                   cClient1FreedCount, cClient2FreedCount, cWorkerFreedCount, cServerFreedCount>>

\* 15. Finish replace_client(worker, client2) with success:
\*     transfer worker ownership to client 2, release worker op ref and old client 1 ref.
FinishReplaceClientOk ==
    /\ inFlightReplaceC2 = 1
    /\ inFlightReplaceC2' = 0
    /\ LET newWInt == wInt - 1
           wDies == wExt = 0 /\ newWInt = 0
       IN
       /\ wPresent' = IF wDies THEN FALSE ELSE wPresent
       /\ wInt' = IF wDies THEN 0 ELSE newWInt
       /\ wClient' = IF wDies THEN 0 ELSE 2
       /\ cWorkerFreedCount' = IF wDies THEN cWorkerFreedCount + 1 ELSE cWorkerFreedCount
       /\ ReleaseClientsCascade(IF wDies THEN 1 ELSE 0, 1, IF wDies THEN 1 ELSE 0)
    /\ UNCHANGED <<rtExt, c1Ext, c2Ext, wExt, srvPresent, srvExt,
                   inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending, cServerFreedCount>>

\* 16. Finish replace_client(worker, client2) with error:
\*     preserve client 1 ownership, release worker op ref and temporary client 2 ref.
FinishReplaceClientErr ==
    /\ inFlightReplaceC2 = 1
    /\ inFlightReplaceC2' = 0
    /\ LET newWInt == wInt - 1
           wDies == wExt = 0 /\ newWInt = 0
       IN
       /\ wPresent' = IF wDies THEN FALSE ELSE wPresent
       /\ wInt' = IF wDies THEN 0 ELSE newWInt
       /\ wClient' = IF wDies THEN 0 ELSE wClient
       /\ cWorkerFreedCount' = IF wDies THEN cWorkerFreedCount + 1 ELSE cWorkerFreedCount
       /\ ReleaseClientsCascade(IF wDies THEN 1 ELSE 0, IF wDies THEN 1 ELSE 0, 1)
    /\ UNCHANGED <<rtExt, c1Ext, c2Ext, wExt, srvPresent, srvExt,
                   inFlightFinalize, inFlightWorkerOp, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending, cServerFreedCount>>

\* 17. Finish in-flight worker op or finalize_worker_shutdown
FinishWorkerRef(isFinalize) ==
    /\ IF isFinalize THEN inFlightFinalize = 1 ELSE inFlightWorkerOp > 0
    /\ inFlightFinalize' = IF isFinalize THEN 0 ELSE inFlightFinalize
    /\ inFlightWorkerOp' = IF isFinalize THEN inFlightWorkerOp ELSE inFlightWorkerOp - 1
    /\ LET newWInt == wInt - 1
           wDies == wExt = 0 /\ newWInt = 0
       IN
       /\ wPresent' = IF wDies THEN FALSE ELSE wPresent
       /\ wInt' = IF wDies THEN 0 ELSE newWInt
       /\ wClient' = IF wDies THEN 0 ELSE wClient
       /\ cWorkerFreedCount' = IF wDies THEN cWorkerFreedCount + 1 ELSE cWorkerFreedCount
       /\ ReleaseClientsCascade(
              IF wDies THEN 1 ELSE 0,
              IF wDies /\ wClient = 1 THEN 1 ELSE 0,
              IF wDies /\ wClient = 2 THEN 1 ELSE 0
          )
    /\ UNCHANGED <<rtExt, c1Ext, c2Ext, wExt, srvPresent, srvExt,
                   inFlightReplaceC2, inFlightClientOp,
                   cCbInFlight, cCbCancelled, cRtOffloadPending, cServerFreedCount>>

\* 18. Explicit terminal stuttering once all handles, callbacks, and offloaded drops have drained.
StutterTerminal ==
    /\ ~rtPresent /\ ~c1Present /\ ~c2Present /\ ~wPresent /\ ~srvPresent
    /\ cCbInFlight = 0 /\ cRtOffloadPending = 0
    /\ UNCHANGED vars

Next ==
    \/ ConnectClient1
    \/ ConnectClient2
    \/ CreateWorker
    \/ StartServer
    \/ ShutdownServer
    \/ ShutdownRuntime
    \/ CloseClient1
    \/ CloseClient2
    \/ BeginClientOp
    \/ FinishClientOp
    \/ BeginWorkerOp
    \/ BeginReplaceClient
    \/ FinishReplaceClientOk
    \/ FinishReplaceClientErr
    \/ BeginFinalizeWorker
    \/ SpawnTokioCallback
    \/ CancelTokioCallback
    \/ CompleteTokioCallback
    \/ CompleteDetachedRuntimeDrop
    \/ FinishWorkerRef(TRUE)
    \/ FinishWorkerRef(FALSE)
    \/ StutterTerminal

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

\* 1. No double-free on any native handle.
NoDoubleFree ==
    /\ cRtFreedCount <= 1
    /\ cClient1FreedCount <= 1
    /\ cClient2FreedCount <= 1
    /\ cWorkerFreedCount <= 1
    /\ cServerFreedCount <= 1

\* 2. Parent runtime cannot be freed while any child, worker, or Tokio callback is alive.
NoUseAfterFree ==
    /\ (c1Present \/ c2Present \/ wPresent \/ srvPresent \/ cCbInFlight > 0) => cRtFreedCount = 0
    /\ wPresent => ((wClient = 1 => c1Present) /\ (wClient = 2 => c2Present))
    /\ cCbInFlight > 0 => cRtRefs >= 1

\* 3. Exact refcount conservation between LiveRegistry internal_refs and owners.
RefcountConservation ==
    /\ rtInt = (IF c1Present THEN 1 ELSE 0)
             + (IF c2Present THEN 1 ELSE 0)
             + (IF srvPresent THEN 1 ELSE 0)
    /\ c1Int = (IF wPresent /\ wClient = 1 THEN 1 ELSE 0)
             + inFlightClientOp
    /\ c2Int = (IF wPresent /\ wClient = 2 THEN 1 ELSE 0)
             + inFlightReplaceC2
    /\ wInt = inFlightWorkerOp + inFlightReplaceC2 + inFlightFinalize
    /\ cRtRefs = (IF rtPresent THEN 1 ELSE 0)
               + (IF c1Present THEN 1 ELSE 0)
               + (IF c2Present THEN 1 ELSE 0)
               + (IF wPresent THEN 1 ELSE 0)
               + (IF srvPresent THEN 1 ELSE 0)
               + cCbInFlight

\* 4. Detached runtime drop offload only occurs once every live handle and callback ref has drained.
OffloadOnlyWhenLastRef ==
    cRtOffloadPending = 1 =>
        (cRtRefs = 0 /\ cRtFreedCount = 0 /\ ~rtPresent /\ ~c1Present /\ ~c2Present /\ ~wPresent /\ ~srvPresent /\ cCbInFlight = 0)

Invariant ==
    /\ NoDoubleFree
    /\ NoUseAfterFree
    /\ RefcountConservation
    /\ OffloadOnlyWhenLastRef

=============================================================================
