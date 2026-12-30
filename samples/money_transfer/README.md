# `samples/money_transfer`

Flagship standalone Blood Temporal sample demonstrating the iconic Money Transfer workflow in ADR-0001–0006 DX:

- Stateful `@derive(temporal.Workflow)` (`MoneyTransfer`) with read-only `@temporal.Query` (`status`) and validated `@temporal.Update` (`approve_hold`)
- Idempotent simulated banking `@derive(temporal.Activities)` (`Account.{withdraw, deposit, refund}`) with deterministic idempotency keys
- Saga refund compensation inside `temporal.workflow.with_detached_cancellation`
- Multi-case live `expected.json` verifying:
  1. `successful_transfer` — auto-approved withdraw + deposit + deterministic `Receipt`
  2. `approval_required` — read-only `status` query, validated `approve_hold` update, then transfer
  3. `deposit_failure_refund` — non-retryable `AccountClosed` deposit failure followed by exactly one compensating `Account.refund`
  4. `invalid_approval_rejected` — rejected empty approver update leaves workflow state unchanged, followed by valid approval

## Verify via harness

```sh
scripts/run-samples.sh --hermetic --sample money_transfer
scripts/run-samples.sh --live --sample money_transfer
```
