use std::time::Duration;
use temporalio_common::protos::temporal::api::common::v1::RetryPolicy;
use temporalio_macros::{activities, workflow, workflow_methods};
use temporalio_sdk::{
    ActivityCancellationType, ActivityExecutionError, ActivityOptions, ContinueAsNewOptions,
    SyncWorkflowContext, WorkflowCancellationToken, WorkflowContext, WorkflowContextView,
    WorkflowResult,
    activities::{ActivityContext, ActivityError},
};

/// Shared activities for the 5 cross-SDK replay scenarios.
#[derive(Clone, Default)]
pub struct CrossReplayActivities;

#[activities]
impl CrossReplayActivities {
    #[activity(name = "FlakyActivity")]
    pub async fn flaky_activity(
        ctx: ActivityContext,
        input: String,
    ) -> Result<String, ActivityError> {
        let attempt = ctx.info().attempt;
        if attempt < 3 {
            return Err(ActivityError::from(anyhow::anyhow!(
                "transient failure on attempt {attempt} for {input}"
            )));
        }
        Ok(format!("succeeded-on-attempt-{attempt}:{input}"))
    }

    #[activity(name = "LongActivity")]
    pub async fn long_activity(
        ctx: ActivityContext,
        _input: String,
    ) -> Result<String, ActivityError> {
        for _ in 0..100 {
            if ctx.is_cancelled() {
                return Err(ActivityError::cancelled());
            }
            ctx.record_heartbeat(()).await?;
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        Ok("completed-without-cancel".to_string())
    }

    #[activity(name = "CleanupActivity")]
    pub async fn cleanup_activity(
        _ctx: ActivityContext,
        input: String,
    ) -> Result<String, ActivityError> {
        Ok(format!("cleaned-up:{input}"))
    }

    #[activity(name = "StepActivity")]
    pub async fn step_activity(
        _ctx: ActivityContext,
        iteration: i32,
    ) -> Result<String, ActivityError> {
        Ok(format!("step-{iteration}"))
    }

    #[activity(name = "EvolvingActivity")]
    pub async fn evolving_activity(
        _ctx: ActivityContext,
        input: String,
    ) -> Result<String, ActivityError> {
        Ok(format!("evolved:{input}"))
    }
}

// ---------------------------------------------------------------------------
// 1. Activity Retries
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct ActivityRetryWorkflow;

#[workflow_methods]
impl ActivityRetryWorkflow {
    #[run(name = "ActivityRetryWorkflow")]
    pub async fn run(ctx: &mut WorkflowContext<Self>, input: String) -> WorkflowResult<String> {
        let retry_policy = RetryPolicy {
            initial_interval: Some(Duration::from_millis(50).try_into().unwrap()),
            backoff_coefficient: 1.5,
            maximum_attempts: 5,
            ..Default::default()
        };
        let result = ctx
            .execute_activity(
                CrossReplayActivities::flaky_activity,
                input,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10))
                    .retry_policy(retry_policy)
                    .build(),
            )
            .await?;
        Ok(format!("retry-ok:{result}"))
    }
}

// ---------------------------------------------------------------------------
// 2. Workflow / Activity Cancellation with Detached Cleanup
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct CancelWithCleanupWorkflow;

#[workflow_methods]
impl CancelWithCleanupWorkflow {
    #[run(name = "CancelWithCleanupWorkflow")]
    pub async fn run(ctx: &mut WorkflowContext<Self>, input: String) -> WorkflowResult<String> {
        let long_res = ctx
            .execute_activity(
                CrossReplayActivities::long_activity,
                input.clone(),
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(60))
                    .heartbeat_timeout(Duration::from_secs(5))
                    .cancellation_type(ActivityCancellationType::WaitCancellationCompleted)
                    .build(),
            )
            .await;

        match long_res {
            Ok(value) => Ok(value),
            Err(ActivityExecutionError::Cancelled(_)) => {
                let cleanup = ctx
                    .execute_activity(
                        CrossReplayActivities::cleanup_activity,
                        input,
                        ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10))
                            .cancellation_token(WorkflowCancellationToken::new())
                            .build(),
                    )
                    .await?;
                Ok(cleanup)
            }
            Err(err) => Err(err.into()),
        }
    }
}

// ---------------------------------------------------------------------------
// 3. Signals, Queries, and Updates
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct SignalQueryUpdateWorkflow {
    counter: i32,
}

#[workflow_methods]
impl SignalQueryUpdateWorkflow {
    #[run(name = "SignalQueryUpdateWorkflow")]
    pub async fn run(ctx: &mut WorkflowContext<Self>, target: i32) -> WorkflowResult<i32> {
        ctx.wait_condition(|s| s.counter >= target).await?;
        Ok(ctx.state(|s| s.counter))
    }

    #[signal(name = "increment")]
    pub fn increment(&mut self, _ctx: &mut SyncWorkflowContext<Self>, amount: i32) {
        self.counter += amount;
    }

    #[query(name = "get_counter")]
    pub fn get_counter(&self, _ctx: &WorkflowContextView) -> i32 {
        self.counter
    }

    #[update_validator(set_counter)]
    fn validate_set_counter(
        &self,
        _ctx: &WorkflowContextView,
        value: &i32,
    ) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        if *value < 0 {
            Err("counter must be non-negative".into())
        } else {
            Ok(())
        }
    }

    #[update(name = "set_counter")]
    pub fn set_counter(&mut self, _ctx: &mut SyncWorkflowContext<Self>, value: i32) -> i32 {
        let old = self.counter;
        self.counter = value;
        old
    }
}

// ---------------------------------------------------------------------------
// 4. Continue-As-New
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct ContinueAsNewWorkflow;

#[workflow_methods]
impl ContinueAsNewWorkflow {
    #[run(name = "ContinueAsNewWorkflow")]
    pub async fn run(ctx: &mut WorkflowContext<Self>, iteration: i32) -> WorkflowResult<String> {
        let step = ctx
            .execute_activity(
                CrossReplayActivities::step_activity,
                iteration,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10)).build(),
            )
            .await?;

        if iteration < 1 {
            ctx.continue_as_new(iteration + 1, ContinueAsNewOptions::default())?;
        }

        Ok(format!("can-complete:{step}"))
    }
}

// ---------------------------------------------------------------------------
// 5. Compatible Workflow Evolution (v1 records -> v2 replays with new timeout & retry policy)
// ---------------------------------------------------------------------------

#[workflow]
#[derive(Default)]
pub struct CompatibleEvolutionWorkflowV1;

#[workflow_methods]
impl CompatibleEvolutionWorkflowV1 {
    #[run(name = "CompatibleEvolutionWorkflow")]
    pub async fn run(ctx: &mut WorkflowContext<Self>, input: String) -> WorkflowResult<String> {
        let retry_policy = RetryPolicy {
            initial_interval: Some(Duration::from_millis(100).try_into().unwrap()),
            backoff_coefficient: 2.0,
            maximum_attempts: 2,
            ..Default::default()
        };
        let res = ctx
            .execute_activity(
                CrossReplayActivities::evolving_activity,
                input,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(10))
                    .retry_policy(retry_policy)
                    .build(),
            )
            .await?;
        Ok(res)
    }
}

#[workflow]
#[derive(Default)]
pub struct CompatibleEvolutionWorkflowV2;

#[workflow_methods]
impl CompatibleEvolutionWorkflowV2 {
    #[run(name = "CompatibleEvolutionWorkflow")]
    pub async fn run(ctx: &mut WorkflowContext<Self>, input: String) -> WorkflowResult<String> {
        // Compatible evolution: changed timeout (10s -> 30s) and retry policy (2 -> 5 attempts,
        // backoff 2.0 -> 3.0) without altering command sequence or activity type.
        let retry_policy = RetryPolicy {
            initial_interval: Some(Duration::from_millis(250).try_into().unwrap()),
            backoff_coefficient: 3.0,
            maximum_attempts: 5,
            ..Default::default()
        };
        let res = ctx
            .execute_activity(
                CrossReplayActivities::evolving_activity,
                input,
                ActivityOptions::with_start_to_close_timeout(Duration::from_secs(30))
                    .retry_policy(retry_policy)
                    .build(),
            )
            .await?;
        Ok(res)
    }
}

/// Negative control: emits a timer instead of an activity to prove the replayer rejects non-determinism.
#[workflow]
#[derive(Default)]
pub struct IncompatibleEvolutionWorkflow;

#[workflow_methods]
impl IncompatibleEvolutionWorkflow {
    #[run(name = "CompatibleEvolutionWorkflow")]
    pub async fn run(ctx: &mut WorkflowContext<Self>, _input: String) -> WorkflowResult<String> {
        ctx.timer(Duration::from_secs(1)).await;
        Ok("incompatible".to_string())
    }
}
