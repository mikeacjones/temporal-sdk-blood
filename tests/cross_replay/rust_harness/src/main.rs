mod proto_json;
mod sample_workflows;
mod workflows;

use anyhow::{Context, Result, bail};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use temporalio_client::{
    Client, ClientOptions, Connection, ConnectionOptions, WorkflowCancelOptions,
    WorkflowExecuteUpdateOptions, WorkflowFetchHistoryOptions, WorkflowGetResultOptions,
    WorkflowHistory, WorkflowQueryOptions, WorkflowSignalOptions, WorkflowStartOptions,
};
use temporalio_common::protos::temporal::api::history::v1::History;
use temporalio_sdk::{
    Runtime, Worker, WorkerOptions,
    workflow_replayer::{
        WorkflowReplayError, WorkflowReplayFailure, WorkflowReplayer, WorkflowReplayerOptions,
    },
};
use url::Url;
use sample_workflows::{
    CounterWorkflow, GreetChildWorkflow, GreetPatchedWorkflow, MoneyTransferWorkflow,
    NegChangedActivityWorkflow, NegChangedMarkerWorkflow, NegExtraActivityWorkflow,
    NegIncompatibleOrderWorkflow, NegMissingTimerWorkflow, PriceOrderWorkflow,
    RunCancellationSagaWorkflow, RunPaginatedWorkflow, RunParentWorkflow, SampleActivities,
    SayHelloWorkflow, WaitTimerWorkflow,
};
use workflows::{
    ActivityRetryWorkflow, CancelWithCleanupWorkflow, CompatibleEvolutionWorkflowV1,
    CompatibleEvolutionWorkflowV2, ContinueAsNewWorkflow, CrossReplayActivities,
    IncompatibleEvolutionWorkflow, SignalQueryUpdateWorkflow,
};

const SCENARIOS: &[&str] = &[
    "activity_retries",
    "cancel_with_cleanup",
    "signal_query_update",
    "continue_as_new",
    "compatible_evolution",
];

/// Exit code reserved strictly for genuine replay nondeterminism so callers can
/// distinguish nondeterminism from parse, registration, or unknown-workflow errors.
const EXIT_NONDETERMINISM: i32 = 10;

fn usage() -> ! {
    eprintln!(
        "Usage:\n\
         \x20 cross-replay-rust record --server <host:port> [--namespace <ns>] --out-dir <dir>\n\
         \x20 cross-replay-rust replay --in-dir <dir>\n\
         \x20 cross-replay-rust sample-worker --server <host:port> [--namespace <ns>] --task-queue <tq> --sample <name>\n\
         \x20 cross-replay-rust replay-file --sample <name> --history <path> [--negative <kind>]"
    );
    std::process::exit(2);
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        usage();
    }

    match args[0].as_str() {
        "record" => {
            let mut server = "127.0.0.1:7233".to_string();
            let mut namespace = "default".to_string();
            let mut out_dir: Option<PathBuf> = None;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--server" => {
                        i += 1;
                        server = args.get(i).cloned().unwrap_or_else(|| usage());
                    }
                    "--namespace" => {
                        i += 1;
                        namespace = args.get(i).cloned().unwrap_or_else(|| usage());
                    }
                    "--out-dir" => {
                        i += 1;
                        out_dir =
                            Some(PathBuf::from(args.get(i).cloned().unwrap_or_else(|| usage())));
                    }
                    _ => usage(),
                }
                i += 1;
            }
            let out_dir = out_dir.unwrap_or_else(|| usage());
            record_all(&server, &namespace, &out_dir).await
        }
        "replay" => {
            let mut in_dir: Option<PathBuf> = None;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--in-dir" => {
                        i += 1;
                        in_dir =
                            Some(PathBuf::from(args.get(i).cloned().unwrap_or_else(|| usage())));
                    }
                    _ => usage(),
                }
                i += 1;
            }
            let in_dir = in_dir.unwrap_or_else(|| usage());
            replay_all(&in_dir).await
        }
        "sample-worker" => {
            let mut server = "127.0.0.1:7233".to_string();
            let mut namespace = "default".to_string();
            let mut task_queue: Option<String> = None;
            let mut sample: Option<String> = None;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--server" => {
                        i += 1;
                        server = args.get(i).cloned().unwrap_or_else(|| usage());
                    }
                    "--namespace" => {
                        i += 1;
                        namespace = args.get(i).cloned().unwrap_or_else(|| usage());
                    }
                    "--task-queue" => {
                        i += 1;
                        task_queue = Some(args.get(i).cloned().unwrap_or_else(|| usage()));
                    }
                    "--sample" => {
                        i += 1;
                        sample = Some(args.get(i).cloned().unwrap_or_else(|| usage()));
                    }
                    _ => usage(),
                }
                i += 1;
            }
            let task_queue = task_queue.unwrap_or_else(|| usage());
            let sample = sample.unwrap_or_else(|| usage());
            run_sample_worker(&server, &namespace, &task_queue, &sample).await
        }
        "replay-file" => {
            let mut sample: Option<String> = None;
            let mut history_path: Option<PathBuf> = None;
            let mut negative: Option<String> = None;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--sample" => {
                        i += 1;
                        sample = Some(args.get(i).cloned().unwrap_or_else(|| usage()));
                    }
                    "--history" => {
                        i += 1;
                        history_path =
                            Some(PathBuf::from(args.get(i).cloned().unwrap_or_else(|| usage())));
                    }
                    "--negative" => {
                        i += 1;
                        negative = Some(args.get(i).cloned().unwrap_or_else(|| usage()));
                    }
                    _ => usage(),
                }
                i += 1;
            }
            let sample = sample.unwrap_or_else(|| usage());
            let history_path = history_path.unwrap_or_else(|| usage());
            replay_single_file(&sample, &history_path, negative.as_deref()).await
        }
        _ => usage(),
    }
}

async fn run_sample_worker(
    server: &str,
    namespace: &str,
    task_queue: &str,
    sample: &str,
) -> Result<()> {
    let runtime = Runtime::from_current_tokio(Default::default())?;
    let target_url = if server.starts_with("http://") || server.starts_with("https://") {
        Url::parse(server)?
    } else {
        Url::parse(&format!("http://{server}"))?
    };
    let conn_opts = ConnectionOptions::new(target_url).build();
    let connection = Connection::connect(conn_opts).await?;
    let client = Client::new(
        connection,
        ClientOptions::new(namespace.to_string()).build(),
    )?;

    let mut builder = WorkerOptions::new(task_queue.to_string());
    builder = match sample {
        "hello_activity" => builder
            .register_workflow::<SayHelloWorkflow>()?
            .register_activities(SampleActivities),
        "hello_timer" => builder.register_workflow::<WaitTimerWorkflow>()?,
        "hello_signal_query_update" => builder.register_workflow::<CounterWorkflow>()?,
        "hello_child_workflow" => builder
            .register_workflow::<RunParentWorkflow>()?
            .register_workflow::<GreetChildWorkflow>()?,
        "hello_continue_as_new" => builder.register_workflow::<RunPaginatedWorkflow>()?,
        "hello_local_activity" => builder
            .register_workflow::<PriceOrderWorkflow>()?
            .register_activities(SampleActivities),
        "hello_cancellation_saga" => builder
            .register_workflow::<RunCancellationSagaWorkflow>()?
            .register_activities(SampleActivities),
        "hello_patching" => builder
            .register_workflow::<GreetPatchedWorkflow>()?
            .register_activities(SampleActivities),
        "money_transfer" => builder
            .register_workflow::<MoneyTransferWorkflow>()?
            .register_activities(SampleActivities),
        other => bail!("unsupported Rust sample worker: '{other}'"),
    };

    let mut worker = Worker::new(&runtime, client, builder.build())?;
    let shutdown_handle = worker.shutdown_handle();

    let signal_fut = async move {
        #[cfg(unix)]
        {
            use tokio::signal::unix::{SignalKind, signal};
            let mut sigterm = signal(SignalKind::terminate()).expect("SIGTERM handler");
            tokio::select! {
                _ = tokio::signal::ctrl_c() => {}
                _ = sigterm.recv() => {}
            }
        }
        #[cfg(not(unix))]
        {
            let _ = tokio::signal::ctrl_c().await;
        }
        shutdown_handle();
    };

    tokio::select! {
        res = worker.run() => {
            res.map_err(|e| anyhow::anyhow!("Rust sample worker failed: {e}"))?;
        }
        _ = signal_fut => {}
    }
    Ok(())
}

async fn replay_single_file(
    sample: &str,
    history_path: &Path,
    negative: Option<&str>,
) -> Result<()> {
    let bytes = fs::read(history_path)
        .with_context(|| format!("failed to read history file {}", history_path.display()))?;
    let history_proto = proto_json::history_from_canonical_json(&bytes)
        .with_context(|| format!("HISTORY_PARSE: {}", history_path.display()))?;
    let history = WorkflowHistory::from(history_proto);

    let builder = WorkflowReplayerOptions::new();
    let opts = if let Some(neg_kind) = negative {
        match neg_kind {
            "changed_activity_type" => builder.register_workflow::<NegChangedActivityWorkflow>()?,
            "missing_timer" => builder.register_workflow::<NegMissingTimerWorkflow>()?,
            "extra_activity" => builder.register_workflow::<NegExtraActivityWorkflow>()?,
            "changed_marker" => builder.register_workflow::<NegChangedMarkerWorkflow>()?,
            "incompatible_order" => builder.register_workflow::<NegIncompatibleOrderWorkflow>()?,
            other => bail!("REGISTRATION: unknown negative control '{other}'"),
        }
        .build()
    } else {
        match sample {
            "hello_activity" => builder.register_workflow::<SayHelloWorkflow>()?,
            "hello_timer" => builder.register_workflow::<WaitTimerWorkflow>()?,
            "hello_signal_query_update" => builder.register_workflow::<CounterWorkflow>()?,
            "hello_child_workflow" => builder
                .register_workflow::<RunParentWorkflow>()?
                .register_workflow::<GreetChildWorkflow>()?,
            "hello_continue_as_new" => builder.register_workflow::<RunPaginatedWorkflow>()?,
            "hello_local_activity" => builder.register_workflow::<PriceOrderWorkflow>()?,
            "hello_cancellation_saga" => {
                builder.register_workflow::<RunCancellationSagaWorkflow>()?
            }
            "hello_patching" => builder.register_workflow::<GreetPatchedWorkflow>()?,
            "money_transfer" => builder.register_workflow::<MoneyTransferWorkflow>()?,
            other => bail!("REGISTRATION: unsupported Rust sample '{other}'"),
        }
        .build()
    };

    let replayer = WorkflowReplayer::new(opts)?;
    match replayer.replay_workflow(history).await {
        Ok(()) => {
            println!("PASS rust-replay-file {sample} ({})", history_path.display());
            Ok(())
        }
        Err(WorkflowReplayError::Replay(WorkflowReplayFailure::Nondeterminism { message })) => {
            eprintln!("NONDETERMINISM: {message}");
            std::process::exit(EXIT_NONDETERMINISM);
        }
        Err(WorkflowReplayError::Replay(WorkflowReplayFailure::InvalidHistory { message })) => {
            bail!("INVALID_HISTORY: {message}");
        }
        Err(WorkflowReplayError::Replay(WorkflowReplayFailure::WorkflowTaskFailure {
            message,
        })) => {
            bail!("WORKFLOW_TASK_FAILURE: {message}");
        }
        Err(err) => {
            bail!("REPLAY_ERROR: {err}");
        }
    }
}

async fn save_history(out_dir: &Path, name: &str, history: WorkflowHistory) -> Result<()> {
    let events = history
        .into_events()
        .await
        .with_context(|| format!("failed to fetch history events for {name}"))?;
    let bytes = proto_json::history_to_canonical_json(&History { events })
        .with_context(|| format!("failed to serialize canonical history JSON for {name}"))?;
    let path = out_dir.join(format!("{name}.json"));
    fs::write(&path, &bytes).with_context(|| format!("failed to write {}", path.display()))?;
    println!("recorded {name} -> {} ({} bytes)", path.display(), bytes.len());
    Ok(())
}

async fn record_all(server: &str, namespace: &str, out_dir: &Path) -> Result<()> {
    fs::create_dir_all(out_dir)?;

    let runtime = Runtime::from_current_tokio(Default::default())?;
    let target_url = if server.starts_with("http://") || server.starts_with("https://") {
        Url::parse(server)?
    } else {
        Url::parse(&format!("http://{server}"))?
    };
    let conn_opts = ConnectionOptions::new(target_url).build();
    let connection = Connection::connect(conn_opts).await?;
    let client = Client::new(
        connection,
        ClientOptions::new(namespace.to_string()).build(),
    )?;

    let suffix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let task_queue = format!("cross-replay-rust-{suffix}");

    let worker_options = WorkerOptions::new(task_queue.clone())
        .register_workflow::<ActivityRetryWorkflow>()?
        .register_workflow::<CancelWithCleanupWorkflow>()?
        .register_workflow::<SignalQueryUpdateWorkflow>()?
        .register_workflow::<ContinueAsNewWorkflow>()?
        .register_workflow::<CompatibleEvolutionWorkflowV1>()?
        .register_activities(CrossReplayActivities::default())
        .build();

    let mut worker = Worker::new(&runtime, client.clone(), worker_options)?;
    let shutdown_handle = worker.shutdown_handle();

    let client_future = async {
        let res: Result<()> = async {
        // 1. Activity Retries
        {
            let wf_id = format!("cr-activity-retries-{suffix}");
            let handle = client
                .start_workflow(
                    ActivityRetryWorkflow::run,
                    "job-1".to_string(),
                    WorkflowStartOptions::new(task_queue.clone(), wf_id).build(),
                )
                .await?;
            let result = handle
                .get_result(WorkflowGetResultOptions::default())
                .await?;
            assert_eq!(result, "retry-ok:succeeded-on-attempt-3:job-1");
            let history = handle.fetch_history(WorkflowFetchHistoryOptions::default());
            save_history(out_dir, "activity_retries", history).await?;
        }

        // 2. Workflow / Activity Cancellation with Detached Cleanup
        {
            let wf_id = format!("cr-cancel-cleanup-{suffix}");
            let handle = client
                .start_workflow(
                    CancelWithCleanupWorkflow::run,
                    "res-9".to_string(),
                    WorkflowStartOptions::new(task_queue.clone(), wf_id).build(),
                )
                .await?;
            // Give the long activity a brief moment to start and heartbeat before cancelling.
            tokio::time::sleep(Duration::from_millis(250)).await;
            handle.cancel(WorkflowCancelOptions::default()).await?;
            let result = handle
                .get_result(WorkflowGetResultOptions::default())
                .await?;
            assert_eq!(result, "cleaned-up:res-9");
            let history = handle.fetch_history(WorkflowFetchHistoryOptions::default());
            save_history(out_dir, "cancel_with_cleanup", history).await?;
        }

        // 3. Signals, Queries, and Updates
        {
            let wf_id = format!("cr-signal-query-update-{suffix}");
            let handle = client
                .start_workflow(
                    SignalQueryUpdateWorkflow::run,
                    10,
                    WorkflowStartOptions::new(task_queue.clone(), wf_id).build(),
                )
                .await?;
            handle
                .signal(
                    SignalQueryUpdateWorkflow::increment,
                    4,
                    WorkflowSignalOptions::default(),
                )
                .await?;
            let queried = handle
                .query(
                    SignalQueryUpdateWorkflow::get_counter,
                    (),
                    WorkflowQueryOptions::default(),
                )
                .await?;
            assert_eq!(queried, 4);
            let prev = handle
                .execute_update(
                    SignalQueryUpdateWorkflow::set_counter,
                    10,
                    WorkflowExecuteUpdateOptions::default(),
                )
                .await?;
            assert_eq!(prev, 4);
            let result = handle
                .get_result(WorkflowGetResultOptions::default())
                .await?;
            assert_eq!(result, 10);
            let history = handle.fetch_history(WorkflowFetchHistoryOptions::default());
            save_history(out_dir, "signal_query_update", history).await?;
        }

        // 4. Continue-As-New (record Run 1 history ending in WorkflowExecutionContinuedAsNew)
        {
            let wf_id = format!("cr-continue-as-new-{suffix}");
            let handle = client
                .start_workflow(
                    ContinueAsNewWorkflow::run,
                    0,
                    WorkflowStartOptions::new(task_queue.clone(), wf_id).build(),
                )
                .await?;
            let result = handle
                .get_result(WorkflowGetResultOptions::default())
                .await?;
            assert_eq!(result, "can-complete:step-1");
            // `handle` is pinned to Run 1's run_id, so fetch_history returns Run 1 ending in ContinueAsNew.
            let history = handle.fetch_history(WorkflowFetchHistoryOptions::default());
            save_history(out_dir, "continue_as_new", history).await?;
        }

        // 5. Compatible Workflow Evolution (recorded with V1)
        {
            let wf_id = format!("cr-compatible-evolution-{suffix}");
            let handle = client
                .start_workflow(
                    CompatibleEvolutionWorkflowV1::run,
                    "v1-payload".to_string(),
                    WorkflowStartOptions::new(task_queue.clone(), wf_id).build(),
                )
                .await?;
            let result = handle
                .get_result(WorkflowGetResultOptions::default())
                .await?;
            assert_eq!(result, "evolved:v1-payload");
            let history = handle.fetch_history(WorkflowFetchHistoryOptions::default());
            save_history(out_dir, "compatible_evolution", history).await?;
        }

        Ok(())
        }
        .await;
        shutdown_handle();
        res
    };

    let (worker_res, client_res) = tokio::join!(worker.run(), client_future);
    client_res?;
    worker_res.map_err(|e| anyhow::anyhow!("worker run failed: {e}"))?;
    Ok(())
}

async fn replay_all(in_dir: &Path) -> Result<()> {
    let replayer_opts = WorkflowReplayerOptions::new()
        .register_workflow::<ActivityRetryWorkflow>()?
        .register_workflow::<CancelWithCleanupWorkflow>()?
        .register_workflow::<SignalQueryUpdateWorkflow>()?
        .register_workflow::<ContinueAsNewWorkflow>()?
        .register_workflow::<CompatibleEvolutionWorkflowV2>()?
        .build();
    let replayer = WorkflowReplayer::new(replayer_opts)?;

    let mut failures = Vec::new();
    for scenario in SCENARIOS {
        let path = in_dir.join(format!("{scenario}.json"));
        let bytes = fs::read(&path)
            .with_context(|| format!("failed to read history file {}", path.display()))?;
        let history_proto = proto_json::history_from_canonical_json(&bytes)
            .with_context(|| format!("failed to parse canonical history JSON {}", path.display()))?;
        let history = WorkflowHistory::from(history_proto);
        match replayer.replay_workflow(history).await {
            Ok(()) => println!("PASS rust-replay {scenario}"),
            Err(err) => {
                eprintln!("FAIL rust-replay {scenario}: {err}");
                failures.push(format!("{scenario}: {err}"));
            }
        }
    }

    // Negative control: ensure IncompatibleEvolutionWorkflow fails replay on compatible_evolution.json.
    {
        let path = in_dir.join("compatible_evolution.json");
        let bytes = fs::read(&path)?;
        let history_proto = proto_json::history_from_canonical_json(&bytes)?;
        let history = WorkflowHistory::from(history_proto);
        let neg_opts = WorkflowReplayerOptions::new()
            .register_workflow::<IncompatibleEvolutionWorkflow>()?
            .build();
        let neg_replayer = WorkflowReplayer::new(neg_opts)?;
        match neg_replayer.replay_workflow(history).await {
            Ok(()) => {
                let msg =
                    "negative_nondeterminism: expected replay failure, but succeeded".to_string();
                eprintln!("FAIL rust-replay {msg}");
                failures.push(msg);
            }
            Err(WorkflowReplayError::Replay(WorkflowReplayFailure::Nondeterminism { .. })) => {
                println!(
                    "PASS rust-replay negative_nondeterminism (rejected incompatible evolution)"
                );
            }
            Err(other) => {
                let msg = format!(
                    "negative_nondeterminism: expected Nondeterminism, got {other}"
                );
                eprintln!("FAIL rust-replay {msg}");
                failures.push(msg);
            }
        }
    }

    if !failures.is_empty() {
        bail!(
            "{} Rust replay scenario(s) failed:\n  {}",
            failures.len(),
            failures.join("\n  ")
        );
    }
    Ok(())
}
