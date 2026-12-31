//! Bidirectional conversion between canonical Temporal Proto3 JSON
//! (`temporal.api.history.v1.History`, as emitted by Temporal CLI / Web UI /
//! `temporalio/features` / Blood SDK) and `temporalio-protos`'s `serde`
//! representation (which uses `pbjson` for `common`/`failure`/`enums`/`sdk` and
//! prost `#[derive(Serialize, Deserialize)]` for `history.v1` events).

use anyhow::{Context, Result, bail};
use serde::Serialize;
use serde_json::{Map, Value};
use temporalio_common::protos::temporal::api::{
    enums::v1::{
        ContinueAsNewInitiator, EventType, ParentClosePolicy, RetryState, TaskQueueKind,
        WorkflowIdReusePolicy, WorkflowTaskFailedCause,
    },
    history::v1::{
        ActivityTaskCancelRequestedEventAttributes, ActivityTaskCanceledEventAttributes,
        ActivityTaskCompletedEventAttributes, ActivityTaskFailedEventAttributes,
        ActivityTaskScheduledEventAttributes, ActivityTaskStartedEventAttributes,
        ActivityTaskTimedOutEventAttributes, ChildWorkflowExecutionCanceledEventAttributes,
        ChildWorkflowExecutionCompletedEventAttributes,
        ChildWorkflowExecutionFailedEventAttributes, ChildWorkflowExecutionStartedEventAttributes,
        ChildWorkflowExecutionTerminatedEventAttributes,
        ChildWorkflowExecutionTimedOutEventAttributes, History, HistoryEvent,
        MarkerRecordedEventAttributes, StartChildWorkflowExecutionFailedEventAttributes,
        StartChildWorkflowExecutionInitiatedEventAttributes, TimerCanceledEventAttributes,
        TimerFiredEventAttributes, TimerStartedEventAttributes,
        UpsertWorkflowSearchAttributesEventAttributes,
        WorkflowExecutionCancelRequestedEventAttributes, WorkflowExecutionCanceledEventAttributes,
        WorkflowExecutionCompletedEventAttributes, WorkflowExecutionContinuedAsNewEventAttributes,
        WorkflowExecutionFailedEventAttributes, WorkflowExecutionSignaledEventAttributes,
        WorkflowExecutionStartedEventAttributes, WorkflowExecutionTerminatedEventAttributes,
        WorkflowExecutionTimedOutEventAttributes, WorkflowExecutionUpdateAcceptedEventAttributes,
        WorkflowExecutionUpdateAdmittedEventAttributes,
        WorkflowExecutionUpdateCompletedEventAttributes,
        WorkflowExecutionUpdateRejectedEventAttributes, WorkflowPropertiesModifiedEventAttributes,
        WorkflowTaskCompletedEventAttributes, WorkflowTaskFailedEventAttributes,
        WorkflowTaskScheduledEventAttributes, WorkflowTaskStartedEventAttributes,
        WorkflowTaskTimedOutEventAttributes,
    },
    taskqueue::v1::TaskQueue,
    update::v1::{Input as UpdateInput, Meta as UpdateMeta, Request as UpdateRequest},
    workflow::v1::{ResetPointInfo, ResetPoints},
};

fn deep_merge(base: &mut Value, overlay: Value) {
    match (base, overlay) {
        (Value::Object(base_map), Value::Object(overlay_map)) => {
            for (k, v) in overlay_map {
                if let Some(existing) = base_map.get_mut(&k) {
                    if existing.is_object() && v.is_object() {
                        deep_merge(existing, v);
                    } else {
                        *existing = v;
                    }
                } else {
                    base_map.insert(k, v);
                }
            }
        }
        (slot, other) => *slot = other,
    }
}

fn default_with_overlay<T: Default + Serialize>(overlay: Value) -> Result<Value> {
    let mut base = serde_json::to_value(T::default())?;
    deep_merge(&mut base, overlay);
    Ok(base)
}

fn fill_event_attr_defaults(variant: &str, overlay: Value) -> Result<Value> {
    match variant {
        "WorkflowExecutionStartedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionStartedEventAttributes>(overlay)
        }
        "WorkflowExecutionCompletedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionCompletedEventAttributes>(overlay)
        }
        "WorkflowExecutionFailedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionFailedEventAttributes>(overlay)
        }
        "WorkflowExecutionTimedOutEventAttributes" => {
            default_with_overlay::<WorkflowExecutionTimedOutEventAttributes>(overlay)
        }
        "WorkflowExecutionCanceledEventAttributes" => {
            default_with_overlay::<WorkflowExecutionCanceledEventAttributes>(overlay)
        }
        "WorkflowExecutionTerminatedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionTerminatedEventAttributes>(overlay)
        }
        "WorkflowExecutionCancelRequestedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionCancelRequestedEventAttributes>(overlay)
        }
        "WorkflowExecutionContinuedAsNewEventAttributes" => {
            default_with_overlay::<WorkflowExecutionContinuedAsNewEventAttributes>(overlay)
        }
        "WorkflowExecutionSignaledEventAttributes" => {
            default_with_overlay::<WorkflowExecutionSignaledEventAttributes>(overlay)
        }
        "WorkflowExecutionUpdateAdmittedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionUpdateAdmittedEventAttributes>(overlay)
        }
        "WorkflowExecutionUpdateAcceptedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionUpdateAcceptedEventAttributes>(overlay)
        }
        "WorkflowExecutionUpdateRejectedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionUpdateRejectedEventAttributes>(overlay)
        }
        "WorkflowExecutionUpdateCompletedEventAttributes" => {
            default_with_overlay::<WorkflowExecutionUpdateCompletedEventAttributes>(overlay)
        }
        "WorkflowTaskScheduledEventAttributes" => {
            default_with_overlay::<WorkflowTaskScheduledEventAttributes>(overlay)
        }
        "WorkflowTaskStartedEventAttributes" => {
            default_with_overlay::<WorkflowTaskStartedEventAttributes>(overlay)
        }
        "WorkflowTaskCompletedEventAttributes" => {
            default_with_overlay::<WorkflowTaskCompletedEventAttributes>(overlay)
        }
        "WorkflowTaskFailedEventAttributes" => {
            default_with_overlay::<WorkflowTaskFailedEventAttributes>(overlay)
        }
        "WorkflowTaskTimedOutEventAttributes" => {
            default_with_overlay::<WorkflowTaskTimedOutEventAttributes>(overlay)
        }
        "ActivityTaskScheduledEventAttributes" => {
            default_with_overlay::<ActivityTaskScheduledEventAttributes>(overlay)
        }
        "ActivityTaskStartedEventAttributes" => {
            default_with_overlay::<ActivityTaskStartedEventAttributes>(overlay)
        }
        "ActivityTaskCompletedEventAttributes" => {
            default_with_overlay::<ActivityTaskCompletedEventAttributes>(overlay)
        }
        "ActivityTaskFailedEventAttributes" => {
            default_with_overlay::<ActivityTaskFailedEventAttributes>(overlay)
        }
        "ActivityTaskTimedOutEventAttributes" => {
            default_with_overlay::<ActivityTaskTimedOutEventAttributes>(overlay)
        }
        "ActivityTaskCancelRequestedEventAttributes" => {
            default_with_overlay::<ActivityTaskCancelRequestedEventAttributes>(overlay)
        }
        "ActivityTaskCanceledEventAttributes" => {
            default_with_overlay::<ActivityTaskCanceledEventAttributes>(overlay)
        }
        "TimerStartedEventAttributes" => {
            default_with_overlay::<TimerStartedEventAttributes>(overlay)
        }
        "TimerFiredEventAttributes" => {
            default_with_overlay::<TimerFiredEventAttributes>(overlay)
        }
        "TimerCanceledEventAttributes" => {
            default_with_overlay::<TimerCanceledEventAttributes>(overlay)
        }
        "MarkerRecordedEventAttributes" => {
            default_with_overlay::<MarkerRecordedEventAttributes>(overlay)
        }
        "UpsertWorkflowSearchAttributesEventAttributes" => {
            default_with_overlay::<UpsertWorkflowSearchAttributesEventAttributes>(overlay)
        }
        "WorkflowPropertiesModifiedEventAttributes" => {
            default_with_overlay::<WorkflowPropertiesModifiedEventAttributes>(overlay)
        }
        "StartChildWorkflowExecutionInitiatedEventAttributes" => {
            default_with_overlay::<StartChildWorkflowExecutionInitiatedEventAttributes>(overlay)
        }
        "StartChildWorkflowExecutionFailedEventAttributes" => {
            default_with_overlay::<StartChildWorkflowExecutionFailedEventAttributes>(overlay)
        }
        "ChildWorkflowExecutionStartedEventAttributes" => {
            default_with_overlay::<ChildWorkflowExecutionStartedEventAttributes>(overlay)
        }
        "ChildWorkflowExecutionCompletedEventAttributes" => {
            default_with_overlay::<ChildWorkflowExecutionCompletedEventAttributes>(overlay)
        }
        "ChildWorkflowExecutionFailedEventAttributes" => {
            default_with_overlay::<ChildWorkflowExecutionFailedEventAttributes>(overlay)
        }
        "ChildWorkflowExecutionCanceledEventAttributes" => {
            default_with_overlay::<ChildWorkflowExecutionCanceledEventAttributes>(overlay)
        }
        "ChildWorkflowExecutionTimedOutEventAttributes" => {
            default_with_overlay::<ChildWorkflowExecutionTimedOutEventAttributes>(overlay)
        }
        "ChildWorkflowExecutionTerminatedEventAttributes" => {
            default_with_overlay::<ChildWorkflowExecutionTerminatedEventAttributes>(overlay)
        }
        _ => Ok(overlay),
    }
}

fn snake_to_camel(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut upper_next = false;
    for ch in s.chars() {
        if ch == '_' {
            upper_next = true;
        } else if upper_next {
            out.push(ch.to_ascii_uppercase());
            upper_next = false;
        } else {
            out.push(ch);
        }
    }
    out
}

fn camel_to_snake(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 4);
    for (idx, ch) in s.chars().enumerate() {
        if ch.is_ascii_uppercase() {
            if idx > 0 {
                out.push('_');
            }
            out.push(ch.to_ascii_lowercase());
        } else {
            out.push(ch);
        }
    }
    out
}

fn lower_first(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        None => String::new(),
        Some(first) => first.to_ascii_lowercase().to_string() + chars.as_str(),
    }
}

fn upper_first(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        None => String::new(),
        Some(first) => first.to_ascii_uppercase().to_string() + chars.as_str(),
    }
}

/// Keys whose subtrees are already serialized with `pbjson` (canonical Proto3 JSON)
/// in `temporalio-protos` and must NOT have their keys or values rewritten.
fn is_pbjson_subtree_key(key: &str) -> bool {
    matches!(
        key,
        "input"
            | "result"
            | "args"
            | "payloads"
            | "metadata"
            | "failure"
            | "last_failure"
            | "lastFailure"
            | "details"
            | "header"
            | "memo"
            | "upserted_memo"
            | "upsertedMemo"
            | "search_attributes"
            | "searchAttributes"
            | "retry_policy"
            | "retryPolicy"
            | "success"
            | "sdk_metadata"
            | "sdkMetadata"
            | "metering_metadata"
            | "meteringMetadata"
            | "priority"
            | "root_workflow_execution"
            | "rootWorkflowExecution"
    )
}

fn is_int64_field(snake_key: &str) -> bool {
    snake_key.ends_with("_event_id")
        || matches!(
            snake_key,
            "event_id"
                | "task_id"
                | "version"
                | "attempt"
                | "history_size_bytes"
                | "first_workflow_task_backoff"
                | "first_workflow_task_completed_id"
                | "suggest_continue_as_new_reasons"
        )
}

fn convert_prost_value_to_canonical(val: Value, parent_key: &str) -> Value {
    if is_pbjson_subtree_key(parent_key) {
        return val;
    }
    match val {
        Value::Object(map) => {
            let mut out = Map::new();
            for (k, v) in map {
                if v.is_null() {
                    continue;
                }
                let camel_k = snake_to_camel(&k);
                let converted = if k == "kind" && parent_key == "task_queue" {
                    match v.as_i64().and_then(|n| TaskQueueKind::try_from(n as i32).ok()) {
                        Some(kind) => Value::String(kind.as_str_name().to_string()),
                        None => v,
                    }
                } else if k == "initiator" {
                    match v
                        .as_i64()
                        .and_then(|n| ContinueAsNewInitiator::try_from(n as i32).ok())
                    {
                        Some(init) => Value::String(init.as_str_name().to_string()),
                        None => v,
                    }
                } else if k == "parent_close_policy" {
                    match v
                        .as_i64()
                        .and_then(|n| ParentClosePolicy::try_from(n as i32).ok())
                    {
                        Some(p) => Value::String(p.as_str_name().to_string()),
                        None => v,
                    }
                } else if k == "workflow_id_reuse_policy" {
                    match v
                        .as_i64()
                        .and_then(|n| WorkflowIdReusePolicy::try_from(n as i32).ok())
                    {
                        Some(p) => Value::String(p.as_str_name().to_string()),
                        None => v,
                    }
                } else if k == "outcome" {
                    // Unwrap prost UpdateOutcome oneof: {"value": {"Success": Payloads}} -> {"success": Payloads}
                    if let Some(val_obj) = v.get("value").and_then(Value::as_object) {
                        let mut unwrapped = Map::new();
                        for (ok, ov) in val_obj {
                            unwrapped.insert(lower_first(ok), ov.clone());
                        }
                        Value::Object(unwrapped)
                    } else {
                        convert_prost_value_to_canonical(v, &k)
                    }
                } else if k.ends_with("_event_id") {
                    match v.as_i64() {
                        Some(n) => Value::String(n.to_string()),
                        None => v,
                    }
                } else {
                    convert_prost_value_to_canonical(v, &k)
                };
                out.insert(camel_k, converted);
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(
            items
                .into_iter()
                .map(|item| convert_prost_value_to_canonical(item, parent_key))
                .collect(),
        ),
        other => other,
    }
}

/// Convert a `temporalio-protos` `History` into canonical Temporal Proto3 JSON bytes.
pub fn history_to_canonical_json(history: &History) -> Result<Vec<u8>> {
    let raw = serde_json::to_value(history).context("failed to serialize History to Value")?;
    let events = raw
        .get("events")
        .and_then(Value::as_array)
        .context("serialized History missing events array")?;

    let mut canonical_events = Vec::with_capacity(events.len());
    for ev in events {
        let obj = ev
            .as_object()
            .context("HistoryEvent must be a JSON object")?;
        let mut out = Map::new();

        if let Some(id) = obj.get("event_id").and_then(Value::as_i64) {
            out.insert("eventId".to_string(), Value::String(id.to_string()));
        }
        if let Some(ts) = obj.get("event_time").filter(|v| !v.is_null()) {
            out.insert("eventTime".to_string(), ts.clone());
        }
        if let Some(et_num) = obj.get("event_type").and_then(Value::as_i64) {
            let et_name = EventType::try_from(et_num as i32)
                .map(|e| e.as_str_name().to_string())
                .unwrap_or_else(|_| et_num.to_string());
            out.insert("eventType".to_string(), Value::String(et_name));
        }
        if let Some(ver) = obj.get("version").and_then(Value::as_i64) {
            if ver != 0 {
                out.insert("version".to_string(), Value::String(ver.to_string()));
            }
        }
        if let Some(tid) = obj.get("task_id").and_then(Value::as_i64) {
            if tid != 0 {
                out.insert("taskId".to_string(), Value::String(tid.to_string()));
            }
        }
        if let Some(attrs) = obj.get("attributes").and_then(Value::as_object) {
            for (variant_name, variant_val) in attrs {
                let canonical_attr_key = lower_first(variant_name);
                let converted_val = convert_prost_value_to_canonical(variant_val.clone(), "");
                out.insert(canonical_attr_key, converted_val);
            }
        }
        canonical_events.push(Value::Object(out));
    }

    let mut root = Map::new();
    root.insert("events".to_string(), Value::Array(canonical_events));
    serde_json::to_vec_pretty(&Value::Object(root)).context("failed to encode canonical JSON")
}

fn convert_canonical_value_to_prost(val: Value, parent_snake: &str) -> Value {
    if is_pbjson_subtree_key(parent_snake) {
        return val;
    }
    match val {
        Value::Object(map) => {
            let mut out = Map::new();
            for (k, v) in map {
                let snake_k = camel_to_snake(&k);
                let converted = if snake_k == "kind" && parent_snake == "task_queue" {
                    match v.as_str().and_then(TaskQueueKind::from_str_name) {
                        Some(kind) => Value::from(kind as i32),
                        None => v,
                    }
                } else if snake_k == "initiator" {
                    match v.as_str().and_then(ContinueAsNewInitiator::from_str_name) {
                        Some(init) => Value::from(init as i32),
                        None => v,
                    }
                } else if snake_k == "parent_close_policy" {
                    match v.as_str().and_then(ParentClosePolicy::from_str_name) {
                        Some(p) => Value::from(p as i32),
                        None => v,
                    }
                } else if snake_k == "workflow_id_reuse_policy" {
                    match v.as_str().and_then(WorkflowIdReusePolicy::from_str_name) {
                        Some(p) => Value::from(p as i32),
                        None => v,
                    }
                } else if snake_k == "cause" && parent_snake == "workflow_task_failed" {
                    match v.as_str().and_then(WorkflowTaskFailedCause::from_str_name) {
                        Some(c) => Value::from(c as i32),
                        None => v,
                    }
                } else if snake_k == "retry_state" {
                    match v.as_str().and_then(RetryState::from_str_name) {
                        Some(r) => Value::from(r as i32),
                        None => v,
                    }
                } else if snake_k == "prev_auto_reset_points" {
                    let mut inner = convert_canonical_value_to_prost(v, &snake_k);
                    if let Some(rp_obj) = inner.as_object_mut() {
                        if let Some(Value::Array(pts)) = rp_obj.remove("points") {
                            let filled_pts: Vec<Value> = pts
                                .into_iter()
                                .map(|pt| {
                                    default_with_overlay::<ResetPointInfo>(pt).unwrap_or_default()
                                })
                                .collect();
                            rp_obj.insert("points".to_string(), Value::Array(filled_pts));
                        }
                    }
                    default_with_overlay::<ResetPoints>(inner).unwrap_or_default()
                } else if is_int64_field(&snake_k) {
                    match v.as_str().and_then(|s| s.parse::<i64>().ok()) {
                        Some(n) => Value::from(n),
                        None => v,
                    }
                } else if snake_k == "outcome" {
                    // UpdateOutcome oneof in prost serde is externally tagged:
                    // {"success": Payloads} -> {"value": {"Success": Payloads}}
                    if let Some(outcome_obj) = v.as_object() {
                        let mut inner = Map::new();
                        for (ok, ov) in outcome_obj {
                            inner.insert(upper_first(ok), ov.clone());
                        }
                        let mut wrapped = Map::new();
                        wrapped.insert("value".to_string(), Value::Object(inner));
                        Value::Object(wrapped)
                    } else {
                        v
                    }
                } else if snake_k == "task_queue" {
                    let inner = convert_canonical_value_to_prost(v, &snake_k);
                    default_with_overlay::<TaskQueue>(inner).unwrap_or_default()
                } else if snake_k == "meta" {
                    let inner = convert_canonical_value_to_prost(v, &snake_k);
                    default_with_overlay::<UpdateMeta>(inner).unwrap_or_default()
                } else if snake_k == "accepted_request" || snake_k == "request" {
                    let mut inner = convert_canonical_value_to_prost(v, &snake_k);
                    if let Some(req_obj) = inner.as_object_mut() {
                        if let Some(inp) = req_obj.remove("input") {
                            let merged_inp = default_with_overlay::<UpdateInput>(inp).unwrap_or_default();
                            req_obj.insert("input".to_string(), merged_inp);
                        }
                    }
                    default_with_overlay::<UpdateRequest>(inner).unwrap_or_default()
                } else {
                    convert_canonical_value_to_prost(v, &snake_k)
                };
                out.insert(snake_k, converted);
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(
            items
                .into_iter()
                .map(|item| convert_canonical_value_to_prost(item, parent_snake))
                .collect(),
        ),
        other => other,
    }
}

/// Parse canonical Temporal Proto3 JSON bytes into a `temporalio-protos` `History`.
pub fn history_from_canonical_json(bytes: &[u8]) -> Result<History> {
    let raw: Value = serde_json::from_slice(bytes).context("invalid JSON in history file")?;
    let events = raw
        .get("events")
        .and_then(Value::as_array)
        .context("history JSON missing top-level `events` array")?;

    let mut prost_events = Vec::with_capacity(events.len());
    for ev in events {
        let obj = ev
            .as_object()
            .context("HistoryEvent entry must be a JSON object")?;

        // If already in prost-serde format (`event_id` present), pass through directly.
        if obj.contains_key("event_id") {
            prost_events.push(ev.clone());
            continue;
        }

        let mut out = Map::new();
        let event_id = match obj.get("eventId") {
            Some(Value::String(s)) => s.parse::<i64>().context("invalid eventId")?,
            Some(Value::Number(n)) => n.as_i64().context("invalid numeric eventId")?,
            _ => bail!("HistoryEvent missing eventId"),
        };
        out.insert("event_id".to_string(), Value::from(event_id));

        if let Some(ts) = obj.get("eventTime") {
            out.insert("event_time".to_string(), ts.clone());
        } else {
            out.insert("event_time".to_string(), Value::Null);
        }

        let event_type = match obj.get("eventType") {
            Some(Value::String(s)) => EventType::from_str_name(s)
                .map(|e| e as i32)
                .with_context(|| format!("unknown EventType '{s}'"))?,
            Some(Value::Number(n)) => n.as_i64().context("invalid numeric eventType")? as i32,
            _ => bail!("HistoryEvent missing eventType"),
        };
        out.insert("event_type".to_string(), Value::from(event_type));

        let version = obj
            .get("version")
            .and_then(|v| v.as_str().and_then(|s| s.parse::<i64>().ok()).or_else(|| v.as_i64()))
            .unwrap_or(0);
        out.insert("version".to_string(), Value::from(version));

        let task_id = obj
            .get("taskId")
            .and_then(|v| v.as_str().and_then(|s| s.parse::<i64>().ok()).or_else(|| v.as_i64()))
            .unwrap_or(0);
        out.insert("task_id".to_string(), Value::from(task_id));

        out.insert("worker_may_ignore".to_string(), Value::Bool(false));
        out.insert("user_metadata".to_string(), Value::Null);
        out.insert("links".to_string(), Value::Array(vec![]));
        out.insert("principal".to_string(), Value::Null);
        out.insert("event_group_markers".to_string(), Value::Array(vec![]));

        let mut attrs_enum = Map::new();
        for (k, v) in obj {
            if k.ends_with("EventAttributes") {
                let variant = upper_first(k);
                let parent_hint = if variant == "WorkflowTaskFailedEventAttributes" {
                    "workflow_task_failed"
                } else {
                    ""
                };
                let converted = convert_canonical_value_to_prost(v.clone(), parent_hint);
                let filled = fill_event_attr_defaults(&variant, converted)?;
                attrs_enum.insert(variant, filled);
            }
        }
        if attrs_enum.is_empty() {
            out.insert("attributes".to_string(), Value::Null);
        } else {
            out.insert("attributes".to_string(), Value::Object(attrs_enum));
        }

        let merged_event = default_with_overlay::<HistoryEvent>(Value::Object(out))?;
        prost_events.push(merged_event);
    }

    let mut root = Map::new();
    root.insert("events".to_string(), Value::Array(prost_events));
    serde_json::from_value(Value::Object(root))
        .context("failed to deserialize converted prost History")
}
