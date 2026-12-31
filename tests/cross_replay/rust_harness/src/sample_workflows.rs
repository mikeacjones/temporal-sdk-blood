//! Canonical sample workflow, activity, DTO, and negative-control implementations
//! for the 9 Rust-enabled samples in `tests/cross_replay/sample_matrix.json`.

use serde::{Deserialize, Serialize};
use std::time::Duration;
use temporalio_common::error::ApplicationFailure;
use temporalio_macros::{activities, workflow, workflow_methods};
use temporalio_sdk::{
    ActivityCancellationType, ActivityExecutionError, ActivityOptions, ChildWorkflowOptions,
    ContinueAsNewOptions, LocalActivityOptions, SyncWorkflowContext, WorkflowCancellationToken,
    WorkflowContext, WorkflowContextView, WorkflowResult,
    activities::{ActivityContext, ActivityError},
};

// ---------------------------------------------------------------------------
// DTOs
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GreetInput {
    pub name: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GreetOutput {
    pub greeting: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TimerInput {
    pub label: String,
    pub delay_ms: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TimerOutput {
    pub label: String,
    pub delay_ms: i64,
    pub fired: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CounterInput {
    pub initial: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ParentInput {
    pub name: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ParentOutput {
    pub child_greeting: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct QuoteInput {
    pub sku: String,
    pub quantity: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct QuoteOutput {
    pub sku: String,
    pub total_cents: u64,
}

fn default_max_ticks() -> u64 {
    150
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SagaInput {
    pub order_id: String,
    #[serde(default = "default_max_ticks")]
    pub max_ticks: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SagaReceipt {
    pub order_id: String,
    pub status: String,
    pub cleanup_id: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PatchGreetInput {
    pub name: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PatchGreetOutput {
    pub greeting: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TransferRequest {
    pub reference_id: String,
    pub source_account: String,
    pub target_account: String,
    pub amount_cents: i64,
    #[serde(default)]
    pub require_approval: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TransferReceipt {
    pub reference_id: String,
    pub withdraw_tx: String,
    pub deposit_tx: String,
    pub approved_by: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AccountOp {
    pub idempotency_key: String,
    pub account: String,
    pub amount_cents: i64,
}

// ---------------------------------------------------------------------------
// Activities
// ---------------------------------------------------------------------------

#[derive(Clone, Default)]
pub struct SampleActivities;

#[activities]
impl SampleActivities {
    #[activity(name = "greet")]
    pub async fn greet(
        _ctx: ActivityContext,
        input: GreetInput,
    ) -> Result<GreetOutput, ActivityError> {
        if input.name.is_empty() {
            return Err(ActivityError::from(
                ApplicationFailure::builder(anyhow::anyhow!("name must not be empty"))
                    .type_name("InvalidGreetingInput".to_owned())
                    .non_retryable(true)
                    .build(),
            ));
        }
        Ok(GreetOutput {
            greeting: format!("Hello, {}!", input.name),
        })
    }

    #[activity(name = "wrong_greet")]
    pub async fn wrong_greet(
        _ctx: ActivityContext,
        input: GreetInput,
    ) -> Result<GreetOutput, ActivityError> {
        Ok(GreetOutput {
            greeting: format!("Wrong, {}!", input.name),
        })
    }

    #[activity(name = "compute_quote")]
    pub async fn compute_quote(
        _ctx: ActivityContext,
        input: QuoteInput,
    ) -> Result<QuoteOutput, ActivityError> {
        if input.sku.is_empty() || input.quantity == 0 {
            return Err(ActivityError::from(
                ApplicationFailure::builder(anyhow::anyhow!(
                    "sku must be non-empty and quantity must be positive"
                ))
                .type_name("InvalidQuoteInput".to_owned())
                .non_retryable(true)
                .build(),
            ));
        }
        Ok(QuoteOutput {
            sku: input.sku,
            total_cents: input.quantity * 1_500,
        })
    }

    #[activity(name = "SagaWork.long_running_work")]
    pub async fn long_running_work(
        ctx: ActivityContext,
        input: SagaInput,
    ) -> Result<String, ActivityError> {
        for tick in 1..=input.max_ticks {
            if ctx.is_cancelled() {
                return Err(ActivityError::cancelled());
            }
            ctx.record_heartbeat(tick).await?;
            tokio::select! {
                _ = ctx.cancelled() => {
                    return Err(ActivityError::cancelled());
                }
                _ = tokio::time::sleep(Duration::from_millis(150)) => {}
            }
        }
        Ok(format!("completed:{}", input.order_id))
    }

    #[activity(name = "SagaWork.compensate_work")]
    pub async fn compensate_work(
        _ctx: ActivityContext,
        order_id: String,
    ) -> Result<String, ActivityError> {
        Ok(format!("cleanup:{order_id}"))
    }

    #[activity(name = "greet_legacy")]
    pub async fn greet_legacy(
        _ctx: ActivityContext,
        input: PatchGreetInput,
    ) -> Result<PatchGreetOutput, ActivityError> {
        Ok(PatchGreetOutput {
            greeting: format!("Hello v1, {}!", input.name),
        })
    }

    #[activity(name = "greet_modern")]
    pub async fn greet_modern(
        _ctx: ActivityContext,
        input: PatchGreetInput,
    ) -> Result<PatchGreetOutput, ActivityError> {
        Ok(PatchGreetOutput {
            greeting: format!("Hello v2, {}!", input.name),
        })
    }

    #[activity(name = "Account.withdraw")]
    pub async fn account_withdraw(
        _ctx: ActivityContext,
        op: AccountOp,
    ) -> Result<String, ActivityError> {
        if op.amount_cents <= 0 {
            return Err(ActivityError::from(
                ApplicationFailure::builder(anyhow::anyhow!("amount_cents must be positive"))
                    .type_name("InvalidAmount".to_owned())
                    .non_retryable(true)
                    .build(),
            ));
        }
        Ok(format!(
            "wd:{}:{}:{}",
            op.idempotency_key, op.account, op.amount_cents
        ))
    }

    #[activity(name = "Account.deposit")]
    pub async fn account_deposit(
        _ctx: ActivityContext,
        op: AccountOp,
    ) -> Result<String, ActivityError> {
        if op.account.starts_with("closed-") {
            return Err(ActivityError::from(
                ApplicationFailure::builder(anyhow::anyhow!("target account closed"))
                    .type_name("AccountClosed".to_owned())
                    .non_retryable(true)
                    .build(),
            ));
        }
        Ok(format!(
            "dep:{}:{}:{}",
            op.idempotency_key, op.account, op.amount_cents
        ))
    }

    #[activity(name = "Account.refund")]
    pub async fn account_refund(
        _ctx: ActivityContext,
        op: AccountOp,
    ) -> Result<String, ActivityError> {
        Ok(format!(
            "ref:{}:{}:{}",
            op.idempotency_key, op.account, op.amount_cents
        ))
    }
}

// ---------------------------------------------------------------------------
// 1. hello_activity
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct SayHelloWorkflow;

#[workflow_methods]
impl SayHelloWorkflow {
    #[run(name = "say_hello")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: GreetInput,
    ) -> WorkflowResult<GreetOutput> {
        let out = ctx
            .execute_activity(
                SampleActivities::greet,
                input,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10)).build(),
            )
            .await?;
        Ok(out)
    }
}

// ---------------------------------------------------------------------------
// 2. hello_timer
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct WaitTimerWorkflow;

#[workflow_methods]
impl WaitTimerWorkflow {
    #[run(name = "wait_timer")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: TimerInput,
    ) -> WorkflowResult<TimerOutput> {
        if input.delay_ms <= 0 {
            return Err(
                ApplicationFailure::builder(anyhow::anyhow!("delay_ms must be positive"))
                    .type_name("InvalidTimerInput".to_owned())
                    .non_retryable(true)
                    .build()
                    .into(),
            );
        }
        ctx.timer(Duration::from_millis(input.delay_ms as u64)).await;
        Ok(TimerOutput {
            label: input.label,
            delay_ms: input.delay_ms,
            fired: true,
        })
    }
}

// ---------------------------------------------------------------------------
// 3. hello_signal_query_update
// ---------------------------------------------------------------------------

#[workflow]
pub struct CounterWorkflow {
    value: i64,
    finished: bool,
}

#[workflow_methods]
impl CounterWorkflow {
    #[init]
    pub fn new(_ctx: &WorkflowContextView, input: CounterInput) -> Self {
        Self {
            value: input.initial,
            finished: false,
        }
    }

    #[run(name = "Counter")]
    pub async fn run(ctx: &mut WorkflowContext<Self>) -> WorkflowResult<i64> {
        ctx.wait_condition(|s| s.finished).await?;
        Ok(ctx.state(|s| s.value))
    }

    #[signal(name = "increment")]
    pub fn increment(&mut self, _ctx: &mut SyncWorkflowContext<Self>, delta: i64) {
        self.value += delta;
    }

    #[signal(name = "complete")]
    pub fn complete(&mut self, _ctx: &mut SyncWorkflowContext<Self>) {
        self.finished = true;
    }

    #[query(name = "get_counter")]
    pub fn get_counter(&self, _ctx: &WorkflowContextView) -> i64 {
        self.value
    }

    #[update_validator(set_counter)]
    fn validate_set_counter(
        &self,
        _ctx: &WorkflowContextView,
        next_value: &i64,
    ) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        if *next_value < 0 {
            return Err("counter must be non-negative".into());
        }
        if self.finished {
            return Err("counter workflow already finished".into());
        }
        Ok(())
    }

    #[update(name = "set_counter")]
    pub fn set_counter(&mut self, _ctx: &mut SyncWorkflowContext<Self>, next_value: i64) -> i64 {
        self.value = next_value;
        self.value
    }
}

// ---------------------------------------------------------------------------
// 4. hello_child_workflow
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct GreetChildWorkflow;

#[workflow_methods]
impl GreetChildWorkflow {
    #[run(name = "greet_child")]
    pub async fn run(_ctx: &mut WorkflowContext<Self>, name: String) -> WorkflowResult<String> {
        if name.is_empty() {
            return Err(
                ApplicationFailure::builder(anyhow::anyhow!("child name must not be empty"))
                    .type_name("InvalidChildInput".to_owned())
                    .non_retryable(true)
                    .build()
                    .into(),
            );
        }
        Ok(format!("Hello from child, {name}!"))
    }
}

#[workflow]
#[derive(Default)]
pub struct RunParentWorkflow;

#[workflow_methods]
impl RunParentWorkflow {
    #[run(name = "run_parent")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: ParentInput,
    ) -> WorkflowResult<ParentOutput> {
        let child_wf_id = format!("{}-child", ctx.workflow_id());
        let started = ctx
            .start_child_workflow(
                GreetChildWorkflow::run,
                input.name,
                ChildWorkflowOptions::workflow_id(child_wf_id),
            )
            .await?;
        let child_greeting = started.result().await?;
        Ok(ParentOutput { child_greeting })
    }
}

// ---------------------------------------------------------------------------
// 5. hello_continue_as_new
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct RunPaginatedWorkflow;

#[workflow_methods]
impl RunPaginatedWorkflow {
    #[run(name = "run_paginated")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        mut steps: Vec<String>,
    ) -> WorkflowResult<Vec<String>> {
        if steps.is_empty() {
            return Err(ApplicationFailure::builder(anyhow::anyhow!(
                "steps must contain at least one initial entry"
            ))
            .type_name("InvalidPaginationInput".to_owned())
            .non_retryable(true)
            .build()
            .into());
        }
        if steps.len() < 2 {
            steps.push(format!("step-{}", steps.len() + 1));
            ctx.continue_as_new(steps, ContinueAsNewOptions::default())?;
        }
        Ok(steps)
    }
}

// ---------------------------------------------------------------------------
// 6. hello_local_activity
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct PriceOrderWorkflow;

#[workflow_methods]
impl PriceOrderWorkflow {
    #[run(name = "price_order")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: QuoteInput,
    ) -> WorkflowResult<QuoteOutput> {
        let out = ctx
            .execute_local_activity(
                SampleActivities::compute_quote,
                input,
                LocalActivityOptions::builder()
                    .start_to_close_timeout(Duration::from_secs(5))
                    .build(),
            )
            .await?;
        Ok(out)
    }
}

// ---------------------------------------------------------------------------
// 7. hello_cancellation_saga
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct RunCancellationSagaWorkflow;

#[workflow_methods]
impl RunCancellationSagaWorkflow {
    #[run(name = "run_cancellation_saga")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: SagaInput,
    ) -> WorkflowResult<SagaReceipt> {
        let order_id = input.order_id.clone();
        let work_res = ctx
            .execute_activity(
                SampleActivities::long_running_work,
                input,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(60))
                    .heartbeat_timeout(Duration::from_secs(5))
                    .cancellation_type(ActivityCancellationType::WaitCancellationCompleted)
                    .build(),
            )
            .await;

        match work_res {
            Ok(status) => Ok(SagaReceipt {
                order_id,
                status,
                cleanup_id: String::new(),
            }),
            Err(ActivityExecutionError::Cancelled(_)) => {
                let cleanup_id = ctx
                    .execute_activity(
                        SampleActivities::compensate_work,
                        order_id.clone(),
                        ActivityOptions::with_start_to_close_timeout(Duration::from_secs(15))
                            .cancellation_token(WorkflowCancellationToken::new())
                            .build(),
                    )
                    .await?;
                Ok(SagaReceipt {
                    order_id,
                    status: "compensated".to_string(),
                    cleanup_id,
                })
            }
            Err(err) => Err(err.into()),
        }
    }
}

// ---------------------------------------------------------------------------
// 8. hello_patching
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct GreetPatchedWorkflow;

#[workflow_methods]
impl GreetPatchedWorkflow {
    #[run(name = "greet_patched")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: PatchGreetInput,
    ) -> WorkflowResult<PatchGreetOutput> {
        let opts = ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10)).build();
        let out = if ctx.patched("greeting-v2") {
            ctx.execute_activity(SampleActivities::greet_modern, input, opts)
                .await?
        } else {
            ctx.execute_activity(SampleActivities::greet_legacy, input, opts)
                .await?
        };
        Ok(out)
    }
}

// ---------------------------------------------------------------------------
// 9. money_transfer
// ---------------------------------------------------------------------------

#[workflow]
pub struct MoneyTransferWorkflow {
    request: TransferRequest,
    reference_id: String,
    stage: String,
    hold_approved: bool,
    approved_by: String,
    withdrawn: bool,
    refunded: bool,
}

#[workflow_methods]
impl MoneyTransferWorkflow {
    #[init]
    pub fn new(_ctx: &WorkflowContextView, request: TransferRequest) -> Self {
        let stage = if request.require_approval {
            "awaiting_approval"
        } else {
            "ready"
        };
        let approved_by = if request.require_approval { "" } else { "auto" };
        Self {
            reference_id: request.reference_id.clone(),
            stage: stage.to_string(),
            hold_approved: !request.require_approval,
            approved_by: approved_by.to_string(),
            withdrawn: false,
            refunded: false,
            request,
        }
    }

    #[run(name = "MoneyTransfer")]
    pub async fn run(ctx: &mut WorkflowContext<Self>) -> WorkflowResult<TransferReceipt> {
        let request = ctx.state(|s| s.request.clone());
        if request.require_approval {
            ctx.wait_condition(|s| s.hold_approved).await?;
        }

        ctx.state_mut(|s| s.stage = "withdrawing".to_string());
        let withdraw_tx = ctx
            .execute_activity(
                SampleActivities::account_withdraw,
                AccountOp {
                    idempotency_key: format!("wd-{}", request.reference_id),
                    account: request.source_account.clone(),
                    amount_cents: request.amount_cents,
                },
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(15)).build(),
            )
            .await?;

        ctx.state_mut(|s| {
            s.withdrawn = true;
            s.stage = "depositing".to_string();
        });

        let deposit_res = ctx
            .execute_activity(
                SampleActivities::account_deposit,
                AccountOp {
                    idempotency_key: format!("dep-{}", request.reference_id),
                    account: request.target_account.clone(),
                    amount_cents: request.amount_cents,
                },
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(15)).build(),
            )
            .await;

        let deposit_tx = match deposit_res {
            Ok(tx) => tx,
            Err(err) => {
                let _ = ctx
                    .execute_activity(
                        SampleActivities::account_refund,
                        AccountOp {
                            idempotency_key: format!("ref-{}", request.reference_id),
                            account: request.source_account.clone(),
                            amount_cents: request.amount_cents,
                        },
                        ActivityOptions::with_start_to_close_timeout(Duration::from_secs(15))
                            .cancellation_token(WorkflowCancellationToken::new())
                            .build(),
                    )
                    .await?;
                ctx.state_mut(|s| {
                    s.refunded = true;
                    s.stage = "refunded".to_string();
                });
                return Err(err.into());
            }
        };

        ctx.state_mut(|s| s.stage = "completed".to_string());
        let approved_by = ctx.state(|s| s.approved_by.clone());
        Ok(TransferReceipt {
            reference_id: request.reference_id,
            withdraw_tx,
            deposit_tx,
            approved_by,
        })
    }

    #[query(name = "status")]
    pub fn status(&self, _ctx: &WorkflowContextView) -> String {
        format!(
            "{}:stage={}:withdrawn={}:refunded={}:approved_by={}",
            self.reference_id, self.stage, self.withdrawn, self.refunded, self.approved_by
        )
    }

    #[update_validator(approve_hold)]
    fn validate_approval(
        &self,
        _ctx: &WorkflowContextView,
        approver: &String,
    ) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        if approver.is_empty() {
            return Err("approver must not be empty".into());
        }
        if self.hold_approved {
            return Err("transfer hold already approved".into());
        }
        Ok(())
    }

    #[update(name = "approve_hold")]
    pub fn approve_hold(
        &mut self,
        _ctx: &mut SyncWorkflowContext<Self>,
        approver: String,
    ) -> String {
        self.hold_approved = true;
        self.approved_by = approver.clone();
        self.stage = "approved".to_string();
        format!("approved:{approver}")
    }
}

// ---------------------------------------------------------------------------
// Negative-control workflows (deliberate nondeterminism)
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct NegChangedActivityWorkflow;

#[workflow_methods]
impl NegChangedActivityWorkflow {
    #[run(name = "say_hello")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: GreetInput,
    ) -> WorkflowResult<GreetOutput> {
        let out = ctx
            .execute_activity(
                SampleActivities::wrong_greet,
                input,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10)).build(),
            )
            .await?;
        Ok(out)
    }
}

#[workflow]
#[derive(Default)]
pub struct NegMissingTimerWorkflow;

#[workflow_methods]
impl NegMissingTimerWorkflow {
    #[run(name = "wait_timer")]
    pub async fn run(
        _ctx: &mut WorkflowContext<Self>,
        input: TimerInput,
    ) -> WorkflowResult<TimerOutput> {
        // Deliberately omits ctx.timer(...) to trigger nondeterminism on TimerStarted history.
        Ok(TimerOutput {
            label: input.label,
            delay_ms: input.delay_ms,
            fired: true,
        })
    }
}

#[workflow]
#[derive(Default)]
pub struct NegExtraActivityWorkflow;

#[workflow_methods]
impl NegExtraActivityWorkflow {
    #[run(name = "say_hello")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: GreetInput,
    ) -> WorkflowResult<GreetOutput> {
        let _first = ctx
            .execute_activity(
                SampleActivities::greet,
                input.clone(),
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10)).build(),
            )
            .await?;
        let second = ctx
            .execute_activity(
                SampleActivities::greet,
                input,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10)).build(),
            )
            .await?;
        Ok(second)
    }
}

#[workflow]
#[derive(Default)]
pub struct NegChangedMarkerWorkflow;

#[workflow_methods]
impl NegChangedMarkerWorkflow {
    #[run(name = "greet_patched")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        input: PatchGreetInput,
    ) -> WorkflowResult<PatchGreetOutput> {
        // Deliberately schedules a timer instead of checking the core_patch marker.
        ctx.timer(Duration::from_secs(1)).await;
        Ok(PatchGreetOutput {
            greeting: format!("Wrong, {}!", input.name),
        })
    }
}

#[workflow]
#[derive(Default)]
pub struct NegIncompatibleOrderWorkflow;

#[workflow_methods]
impl NegIncompatibleOrderWorkflow {
    #[run(name = "MoneyTransfer")]
    pub async fn run(
        ctx: &mut WorkflowContext<Self>,
        request: TransferRequest,
    ) -> WorkflowResult<TransferReceipt> {
        // Deliberately schedules deposit before withdraw.
        let deposit_tx = ctx
            .execute_activity(
                SampleActivities::account_deposit,
                AccountOp {
                    idempotency_key: format!("dep-{}", request.reference_id),
                    account: request.target_account.clone(),
                    amount_cents: request.amount_cents,
                },
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(15)).build(),
            )
            .await?;
        Ok(TransferReceipt {
            reference_id: request.reference_id,
            withdraw_tx: String::new(),
            deposit_tx,
            approved_by: "auto".to_string(),
        })
    }
}
