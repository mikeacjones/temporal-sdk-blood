# Safe Message Handlers (`samples.safe_message_handlers`)

Standalone runnable Temporal Blood application demonstrating safe, deterministic
message handling across overlapping signals, validated updates, queries, and
workflow completion:

- **Admission vs. settlement**: `credit` (signal) and `post` (update) admit valid credits through a shared FIFO helper backed by a workflow-local `temporal.workflow.Lock`; `settle` (signal) and final drain apply them one at a time in admission order.
- **Validation**: `validate_post` is read-only and rejects invalid amounts (`< 1` or `> 1,000`), closed admission, or over-capacity requests (`>= 100` accepted credits) without mutating state.
- **Handler draining**: `run` waits for both `closing` and `temporal.workflow.all_handlers_finished()` before draining every remaining active and queued credit.
- **State-borrow discipline**: The SDK forbids suspending while holding a `State.read` or `State.write` borrow; all lock operations inside borrows use non-blocking `try_lock()`, `unlock()`, and `is_locked()`.

## Scope of the workflow-local lock

`temporal.workflow.Lock` serializes logical work strictly inside a single
workflow execution's deterministic event loop. It is not a distributed mutex
across multiple workflows or external resources.

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/safe_message_handlers
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue safe-message-handlers
```

3. Start and interact with the ledger via the Temporal CLI in terminal 3:

```sh
temporal workflow start \
  --workflow-id ledger-1 \
  --type CreditLedger \
  --task-queue safe-message-handlers \
  --input '{"initial":10}'

temporal workflow signal --workflow-id ledger-1 --name credit --input 5
temporal workflow update execute --workflow-id ledger-1 --name post --input 7
temporal workflow query --workflow-id ledger-1 --type snapshot
temporal workflow signal --workflow-id ledger-1 --name finish
temporal workflow show --workflow-id ledger-1
```

## Live contract coverage

The live contract executes sequential interaction steps demonstrating
contention with outstanding accepted work (`accepted: 2, applied: 0, busy: true`)
followed by clean draining on `finish`. Simultaneous client RPC scheduling is
outside this contract.

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --check
bash scripts/run-samples.sh --hermetic --sample safe_message_handlers
bash scripts/run-samples.sh --live --sample safe_message_handlers
```
