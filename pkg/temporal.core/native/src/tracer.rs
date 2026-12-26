//! Production OpenTelemetry tracing backend for `temporal-sdk-blood`.
//!
//! Backs `temporal.core.OtelTracer` and `temporal.core.OtelTracerLayer` with a real
//! `opentelemetry_sdk::trace::SdkTracerProvider` supporting:
//! - `InMemory` (exporter 0): synchronous `SimpleSpanProcessor` + in-memory collector
//!   for deterministic zero-external-infra verification.
//! - `OtlpHttp` (exporter 1): OTLP/HTTP binary protobuf exporter (`opentelemetry-otlp`).
//! - `OtlpGrpc` (exporter 2): OTLP/gRPC tonic exporter (`opentelemetry-otlp`) with native
//!   TLS roots enabled automatically for `https://` / `grpcs://` endpoints.
//!
//! All native tracers live in a process-global checked ID registry (`TRACER_REGISTRY`)
//! holding `Arc<OtelTracerHandle>`. Every FFI entry point clones the `Arc` under lock,
//! drops the lock before executing, and wraps execution in `std::panic::catch_unwind`
//! so stale IDs or concurrent `close` calls can never cause use-after-free.

use opentelemetry::trace::{
    Span as _, SpanContext, SpanId, SpanKind, Status, TraceContextExt as _, TraceFlags, TraceId,
    TraceState, Tracer as _, TracerProvider as _,
};
use opentelemetry::{Context, KeyValue};
use opentelemetry_otlp::{
    Protocol, WithExportConfig as _, WithHttpConfig as _, WithTonicConfig as _,
    tonic_types::transport::ClientTlsConfig,
};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::OTelSdkResult;
use opentelemetry_sdk::trace::{
    SdkTracer, SdkTracerProvider, Span as SdkSpan, SpanData, SpanExporter,
};
use std::collections::HashMap;
use std::ffi::c_void;
use std::str::FromStr as _;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::ThreadId;
use std::time::{SystemTime, UNIX_EPOCH};

/// Synchronous callback delivering a newly registered tracer ID or UTF-8 error message.
pub type TracerHandleCallback = extern "C" fn(
    user_data: *mut c_void,
    ok: u8,
    handle: u64,
    err_ptr: *const u8,
    err_len: libc::size_t,
);

/// Synchronous callback delivering void success or a UTF-8 error message.
pub type TracerVoidCallback = extern "C" fn(
    user_data: *mut c_void,
    ok: u8,
    err_ptr: *const u8,
    err_len: libc::size_t,
);

/// Synchronous callback delivering a borrowed byte buffer (or error text when `ok == 0`).
pub type TracerBytesCallback = extern "C" fn(
    user_data: *mut c_void,
    ok: u8,
    data_ptr: *const u8,
    data_len: libc::size_t,
);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum OtelExporterKind {
    InMemory = 0,
    OtlpHttp = 1,
    OtlpGrpc = 2,
}

impl OtelExporterKind {
    fn from_u8(raw: u8) -> Result<Self, String> {
        match raw {
            0 => Ok(Self::InMemory),
            1 => Ok(Self::OtlpHttp),
            2 => Ok(Self::OtlpGrpc),
            other => Err(format!("invalid OtelExporter code: {other}")),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct ExportedSpan {
    trace_id: String,
    span_id: String,
    parent_span_id: Option<String>,
    name: String,
    kind: u8,
    status_code: u8,
    status_message: String,
    started_at_ns: u64,
    ended_at_ns: u64,
    attributes: Vec<(String, String)>,
}

/// Custom synchronous in-memory `SpanExporter` capturing exported `SpanData`
/// without requiring `opentelemetry_sdk`'s `testing` dev-feature.
#[derive(Clone, Debug, Default)]
struct MemorySpanExporter {
    spans: Arc<Mutex<Vec<ExportedSpan>>>,
}

impl MemorySpanExporter {
    fn new() -> Self {
        Self {
            spans: Arc::new(Mutex::new(Vec::new())),
        }
    }

    fn snapshot(&self) -> Vec<ExportedSpan> {
        self.spans
            .lock()
            .map(|guard| guard.clone())
            .unwrap_or_default()
    }

    fn clear(&self) {
        if let Ok(mut guard) = self.spans.lock() {
            guard.clear();
        }
    }
}

fn system_time_to_ns(ts: SystemTime) -> u64 {
    ts.duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos().min(u64::MAX as u128) as u64)
        .unwrap_or(0)
}

fn span_kind_to_u8(kind: &SpanKind) -> u8 {
    match kind {
        SpanKind::Client => 1,
        SpanKind::Server => 2,
        _ => 0,
    }
}

fn span_kind_from_u8(raw: u8) -> SpanKind {
    match raw {
        1 => SpanKind::Client,
        2 => SpanKind::Server,
        _ => SpanKind::Internal,
    }
}

fn status_to_parts(status: &Status) -> (u8, String) {
    match status {
        Status::Unset => (0, String::new()),
        Status::Ok => (1, String::new()),
        Status::Error { description } => (2, description.to_string()),
    }
}

impl SpanExporter for MemorySpanExporter {
    async fn export(&self, batch: Vec<SpanData>) -> OTelSdkResult {
        if let Ok(mut guard) = self.spans.lock() {
            for span in batch {
                let sc = &span.span_context;
                let parent_span_id = if span.parent_span_id == SpanId::INVALID {
                    None
                } else {
                    Some(span.parent_span_id.to_string())
                };
                let (status_code, status_message) = status_to_parts(&span.status);
                let attributes = span
                    .attributes
                    .into_iter()
                    .map(|kv| (kv.key.to_string(), kv.value.to_string()))
                    .collect();
                guard.push(ExportedSpan {
                    trace_id: sc.trace_id().to_string(),
                    span_id: sc.span_id().to_string(),
                    parent_span_id,
                    name: span.name.into_owned(),
                    kind: span_kind_to_u8(&span.span_kind),
                    status_code,
                    status_message,
                    started_at_ns: system_time_to_ns(span.start_time),
                    ended_at_ns: system_time_to_ns(span.end_time),
                    attributes,
                });
            }
        }
        Ok(())
    }
}

#[derive(Clone, Debug)]
struct ActiveContext {
    traceparent: String,
    tracestate: String,
}

struct ActiveSpanEntry {
    span: SdkSpan,
    owner_thread: ThreadId,
}

struct TracerState {
    active_spans: HashMap<String, ActiveSpanEntry>,
    active_stacks: HashMap<ThreadId, Vec<ActiveContext>>,
}

struct OtelTracerHandle {
    provider: SdkTracerProvider,
    tracer: SdkTracer,
    memory_exporter: Option<MemorySpanExporter>,
    /// Optional internal Tokio runtime kept alive for OTLP gRPC/HTTP async processors.
    _runtime: Option<tokio::runtime::Runtime>,
    state: Mutex<TracerState>,
}

// ---------------------------------------------------------------------------
// Checked native ID registry (eliminates raw pointer FFI & UAF races)
// ---------------------------------------------------------------------------

static NEXT_TRACER_ID: AtomicU64 = AtomicU64::new(1);
static TRACER_REGISTRY: OnceLock<Mutex<HashMap<u64, Arc<OtelTracerHandle>>>> = OnceLock::new();

fn tracer_registry() -> &'static Mutex<HashMap<u64, Arc<OtelTracerHandle>>> {
    TRACER_REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

fn register_tracer(handle: OtelTracerHandle) -> Result<u64, String> {
    let id = NEXT_TRACER_ID.fetch_add(1, Ordering::Relaxed);
    let mut guard = tracer_registry()
        .lock()
        .map_err(|_| "OpenTelemetry tracer registry lock poisoned".to_owned())?;
    guard.insert(id, Arc::new(handle));
    Ok(id)
}

fn lookup_tracer(id: u64) -> Option<Arc<OtelTracerHandle>> {
    if id == 0 {
        return None;
    }
    tracer_registry()
        .lock()
        .ok()
        .and_then(|guard| guard.get(&id).cloned())
}

fn remove_tracer(id: u64) -> Option<Arc<OtelTracerHandle>> {
    if id == 0 {
        return None;
    }
    tracer_registry()
        .lock()
        .ok()
        .and_then(|mut guard| guard.remove(&id))
}

// ---------------------------------------------------------------------------
// Binary reader / writer helpers (little-endian length-prefixed slices)
// ---------------------------------------------------------------------------

struct SliceReader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> SliceReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    fn read_u8(&mut self) -> Result<u8, String> {
        if self.pos >= self.data.len() {
            return Err("unexpected EOF reading u8".to_owned());
        }
        let b = self.data[self.pos];
        self.pos += 1;
        Ok(b)
    }

    fn read_u32_le(&mut self) -> Result<u32, String> {
        if self.data.len().saturating_sub(self.pos) < 4 {
            return Err("unexpected EOF reading u32".to_owned());
        }
        let bytes = [
            self.data[self.pos],
            self.data[self.pos + 1],
            self.data[self.pos + 2],
            self.data[self.pos + 3],
        ];
        self.pos += 4;
        Ok(u32::from_le_bytes(bytes))
    }

    fn read_str(&mut self) -> Result<String, String> {
        let len = self.read_u32_le()? as usize;
        if self.data.len().saturating_sub(self.pos) < len {
            return Err("unexpected EOF reading string".to_owned());
        }
        let slice = &self.data[self.pos..self.pos + len];
        self.pos += len;
        std::str::from_utf8(slice)
            .map(ToOwned::to_owned)
            .map_err(|err| format!("invalid UTF-8 string in tracer payload: {err}"))
    }
}

fn push_len_str(out: &mut Vec<u8>, s: &str) {
    let bytes = s.as_bytes();
    out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(bytes);
}

// ---------------------------------------------------------------------------
// W3C Trace Context parsing & formatting
// ---------------------------------------------------------------------------

/// Parse a W3C `traceparent` (`00-<32-hex>-<16-hex>-<2-hex>`) and optional `tracestate`
/// into an OpenTelemetry `Context` with a remote parent `SpanContext`.
///
/// Returns `None` if `traceparent` is missing, malformed, or has an all-zero
/// `trace_id` / `span_id`. Per the W3C Trace Context processing model, callers
/// MUST drop `tracestate` whenever `traceparent` is invalid.
fn parse_w3c_parent(traceparent: &str, tracestate: &str) -> Option<Context> {
    let mut parts = traceparent.split('-');
    let version = parts.next()?;
    let trace_id_hex = parts.next()?;
    let span_id_hex = parts.next()?;
    let flags_hex = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    if version != "00" || trace_id_hex.len() != 32 || span_id_hex.len() != 16 || flags_hex.len() != 2 {
        return None;
    }
    let trace_id = TraceId::from_hex(trace_id_hex).ok()?;
    let span_id = SpanId::from_hex(span_id_hex).ok()?;
    if trace_id == TraceId::INVALID || span_id == SpanId::INVALID {
        return None;
    }
    let flags_u8 = u8::from_str_radix(flags_hex, 16).ok()?;
    let trace_state = if tracestate.is_empty() {
        TraceState::default()
    } else {
        TraceState::from_str(tracestate).unwrap_or_default()
    };
    let span_ctx = SpanContext::new(
        trace_id,
        span_id,
        TraceFlags::new(flags_u8),
        true,
        trace_state,
    );
    Some(Context::new().with_remote_span_context(span_ctx))
}

fn format_traceparent(sc: &SpanContext) -> String {
    format!(
        "00-{}-{}-{:02x}",
        sc.trace_id(),
        sc.span_id(),
        sc.trace_flags().to_u8()
    )
}

// ---------------------------------------------------------------------------
// Core tracer implementation
// ---------------------------------------------------------------------------

impl OtelTracerHandle {
    fn build(
        exporter: OtelExporterKind,
        service_name: String,
        otlp_endpoint: String,
        headers: HashMap<String, String>,
    ) -> Result<Self, String> {
        let resolved_service = if service_name.is_empty() {
            "temporal-blood".to_owned()
        } else {
            service_name
        };
        let resource = Resource::builder_empty()
            .with_service_name(resolved_service)
            .build();

        let (provider, memory_exporter, runtime) = match exporter {
            OtelExporterKind::InMemory => {
                let exporter = MemorySpanExporter::new();
                let provider = SdkTracerProvider::builder()
                    .with_resource(resource)
                    .with_simple_exporter(exporter.clone())
                    .build();
                (provider, Some(exporter), None)
            }
            OtelExporterKind::OtlpHttp => {
                if otlp_endpoint.is_empty() {
                    return Err("otlp_endpoint must not be empty for OtlpHttp exporter".to_owned());
                }
                let mut builder = opentelemetry_otlp::SpanExporter::builder()
                    .with_http()
                    .with_protocol(Protocol::HttpBinary)
                    .with_endpoint(otlp_endpoint);
                if !headers.is_empty() {
                    builder = builder.with_headers(headers);
                }
                let exporter = builder
                    .build()
                    .map_err(|err| format!("failed to build OTLP HTTP span exporter: {err}"))?;
                let rt = tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(1)
                    .enable_all()
                    .thread_name("temporal-blood-otel")
                    .build()
                    .map_err(|err| format!("failed to build OTel Tokio runtime: {err}"))?;
                let provider = rt.block_on(async {
                    SdkTracerProvider::builder()
                        .with_resource(resource)
                        .with_batch_exporter(exporter)
                        .build()
                });
                (provider, None, Some(rt))
            }
            OtelExporterKind::OtlpGrpc => {
                if otlp_endpoint.is_empty() {
                    return Err("otlp_endpoint must not be empty for OtlpGrpc exporter".to_owned());
                }
                let uses_tls =
                    otlp_endpoint.starts_with("https://") || otlp_endpoint.starts_with("grpcs://");
                let rt = tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(1)
                    .enable_all()
                    .thread_name("temporal-blood-otel")
                    .build()
                    .map_err(|err| format!("failed to build OTel Tokio runtime: {err}"))?;
                let provider = rt.block_on(async {
                    let mut builder = opentelemetry_otlp::SpanExporter::builder()
                        .with_tonic()
                        .with_endpoint(otlp_endpoint);
                    if uses_tls {
                        builder =
                            builder.with_tls_config(ClientTlsConfig::new().with_native_roots());
                    }
                    if !headers.is_empty() {
                        let mut metadata = tonic::metadata::MetadataMap::new();
                        for (k, v) in headers {
                            let key = tonic::metadata::MetadataKey::from_bytes(k.as_bytes())
                                .map_err(|err| format!("invalid gRPC header key '{k}': {err}"))?;
                            let val = tonic::metadata::MetadataValue::try_from(v.as_str())
                                .map_err(|err| format!("invalid gRPC header value for '{k}': {err}"))?;
                            metadata.insert(key, val);
                        }
                        builder = builder.with_metadata(metadata);
                    }
                    let exporter = builder
                        .build()
                        .map_err(|err| format!("failed to build OTLP gRPC span exporter: {err}"))?;
                    Ok::<_, String>(
                        SdkTracerProvider::builder()
                            .with_resource(resource)
                            .with_batch_exporter(exporter)
                            .build(),
                    )
                })?;
                (provider, None, Some(rt))
            }
        };

        let tracer = provider.tracer("temporal-sdk-blood");
        Ok(Self {
            provider,
            tracer,
            memory_exporter,
            _runtime: runtime,
            state: Mutex::new(TracerState {
                active_spans: HashMap::new(),
                active_stacks: HashMap::new(),
            }),
        })
    }

    fn start_span(
        &self,
        name: String,
        kind: SpanKind,
        parent: Option<(String, String)>,
        attributes: Vec<(String, String)>,
    ) -> (String, String) {
        let tid = std::thread::current().id();
        let (parent_cx, incoming_tracestate) = match parent {
            Some((tp, ts)) => match parse_w3c_parent(&tp, &ts) {
                Some(cx) => (cx, ts),
                // W3C Trace Context: invalid traceparent MUST NOT preserve tracestate.
                None => (Context::new(), String::new()),
            },
            None => {
                let top = self
                    .state
                    .lock()
                    .ok()
                    .and_then(|st| st.active_stacks.get(&tid).and_then(|s| s.last()).cloned());
                match top {
                    Some(active) => match parse_w3c_parent(&active.traceparent, &active.tracestate)
                    {
                        Some(cx) => (cx, active.tracestate),
                        None => (Context::new(), String::new()),
                    },
                    None => (Context::new(), String::new()),
                }
            }
        };

        let kvs: Vec<KeyValue> = attributes
            .into_iter()
            .map(|(k, v)| KeyValue::new(k, v))
            .collect();
        let span = self
            .tracer
            .span_builder(name)
            .with_kind(kind)
            .with_attributes(kvs)
            .start_with_context(&self.tracer, &parent_cx);

        let sc = span.span_context();
        let traceparent = format_traceparent(sc);
        let tracestate = {
            let header = sc.trace_state().header();
            if header.is_empty() {
                incoming_tracestate
            } else {
                header
            }
        };

        if let Ok(mut st) = self.state.lock() {
            st.active_spans.insert(
                traceparent.clone(),
                ActiveSpanEntry {
                    span,
                    owner_thread: tid,
                },
            );
            st.active_stacks.entry(tid).or_default().push(ActiveContext {
                traceparent: traceparent.clone(),
                tracestate: tracestate.clone(),
            });
        }

        (traceparent, tracestate)
    }

    fn end_span(&self, traceparent: &str, status_code: u8, error_message: String) {
        let entry = self.state.lock().ok().and_then(|mut st| {
            let removed = st.active_spans.remove(traceparent);
            let tid = removed
                .as_ref()
                .map(|e| e.owner_thread)
                .unwrap_or_else(|| std::thread::current().id());
            if let Some(stack) = st.active_stacks.get_mut(&tid) {
                if let Some(pos) = stack.iter().rposition(|c| c.traceparent == traceparent) {
                    stack.remove(pos);
                }
                if stack.is_empty() {
                    st.active_stacks.remove(&tid);
                }
            }
            removed
        });

        if let Some(mut active) = entry {
            match status_code {
                1 => active.span.set_status(Status::Ok),
                2 => active.span.set_status(Status::error(error_message)),
                _ => active.span.set_status(Status::Unset),
            }
            active.span.end();
        }
    }

    fn current_context(&self) -> Option<(String, String)> {
        let tid = std::thread::current().id();
        self.state.lock().ok().and_then(|st| {
            st.active_stacks
                .get(&tid)
                .and_then(|s| s.last())
                .map(|c| (c.traceparent.clone(), c.tracestate.clone()))
        })
    }

    fn flush(&self) -> Result<(), String> {
        self.provider
            .force_flush()
            .map_err(|err| format!("failed to flush OpenTelemetry tracer: {err}"))
    }

    fn shutdown(&self) -> Result<(), String> {
        if let Ok(mut st) = self.state.lock() {
            for (_, mut active) in st.active_spans.drain() {
                active.span.end();
            }
            st.active_stacks.clear();
        }
        self.provider
            .shutdown()
            .map_err(|err| format!("failed to shut down OpenTelemetry tracer: {err}"))
    }

    fn encode_in_memory_spans(&self) -> Vec<u8> {
        let spans = match &self.memory_exporter {
            Some(exporter) => exporter.snapshot(),
            None => Vec::new(),
        };
        let mut out = Vec::new();
        out.extend_from_slice(&(spans.len() as u32).to_le_bytes());
        for span in spans {
            push_len_str(&mut out, &span.trace_id);
            push_len_str(&mut out, &span.span_id);
            match &span.parent_span_id {
                Some(pid) => {
                    out.push(1u8);
                    push_len_str(&mut out, pid);
                }
                None => out.push(0u8),
            }
            push_len_str(&mut out, &span.name);
            out.push(span.kind);
            out.push(span.status_code);
            push_len_str(&mut out, &span.status_message);
            out.extend_from_slice(&span.started_at_ns.to_le_bytes());
            out.extend_from_slice(&span.ended_at_ns.to_le_bytes());
            out.extend_from_slice(&(span.attributes.len() as u32).to_le_bytes());
            for (k, v) in &span.attributes {
                push_len_str(&mut out, k);
                push_len_str(&mut out, v);
            }
        }
        out
    }

    fn clear_in_memory_spans(&self) {
        if let Some(exporter) = &self.memory_exporter {
            exporter.clear();
        }
    }
}

// ---------------------------------------------------------------------------
// C ABI entry points invoked by `temporal_blood_bridge.c`
// ---------------------------------------------------------------------------

unsafe fn slice_from_raw<'a>(ptr: *const u8, len: libc::size_t) -> &'a [u8] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_new(
    exporter: u8,
    blobs_ptr: *const u8,
    blobs_len: libc::size_t,
    user_data: *mut c_void,
    callback: TracerHandleCallback,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let exporter_kind = OtelExporterKind::from_u8(exporter)?;
        let data = unsafe { slice_from_raw(blobs_ptr, blobs_len) };
        let mut reader = SliceReader::new(data);
        let service_name = reader.read_str()?;
        let otlp_endpoint = reader.read_str()?;
        let header_count = reader.read_u32_le()?;
        let mut headers = HashMap::with_capacity(header_count as usize);
        for _ in 0..header_count {
            let k = reader.read_str()?;
            let v = reader.read_str()?;
            headers.insert(k, v);
        }
        let handle = OtelTracerHandle::build(exporter_kind, service_name, otlp_endpoint, headers)?;
        register_tracer(handle)
    }));

    match outcome {
        Ok(Ok(id)) => {
            callback(user_data, 1, id, std::ptr::null(), 0);
        }
        Ok(Err(msg)) => {
            let bytes = msg.as_bytes();
            callback(user_data, 0, 0, bytes.as_ptr(), bytes.len());
        }
        Err(_) => {
            let msg = b"panic in temporal_blood_core_otel_tracer_new";
            callback(user_data, 0, 0, msg.as_ptr(), msg.len());
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_start_span(
    tracer_id: u64,
    kind: u8,
    blobs_ptr: *const u8,
    blobs_len: libc::size_t,
    user_data: *mut c_void,
    callback: TracerBytesCallback,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let handle = lookup_tracer(tracer_id).ok_or_else(|| "invalid OtelTracer handle".to_owned())?;
        let data = unsafe { slice_from_raw(blobs_ptr, blobs_len) };
        let mut reader = SliceReader::new(data);
        let name = reader.read_str()?;
        let has_parent = reader.read_u8()?;
        let parent = if has_parent != 0 {
            let tp = reader.read_str()?;
            let ts = reader.read_str()?;
            Some((tp, ts))
        } else {
            None
        };
        let attr_count = reader.read_u32_le()?;
        let mut attrs = Vec::with_capacity(attr_count as usize);
        for _ in 0..attr_count {
            let k = reader.read_str()?;
            let v = reader.read_str()?;
            attrs.push((k, v));
        }
        let (traceparent, tracestate) =
            handle.start_span(name, span_kind_from_u8(kind), parent, attrs);
        let mut out = Vec::with_capacity(traceparent.len() + tracestate.len() + 8);
        push_len_str(&mut out, &traceparent);
        push_len_str(&mut out, &tracestate);
        Ok::<_, String>(out)
    }));

    match outcome {
        Ok(Ok(bytes)) => callback(user_data, 1, bytes.as_ptr(), bytes.len()),
        Ok(Err(msg)) => {
            let b = msg.as_bytes();
            callback(user_data, 0, b.as_ptr(), b.len());
        }
        Err(_) => {
            let msg = b"panic in temporal_blood_core_otel_tracer_start_span";
            callback(user_data, 0, msg.as_ptr(), msg.len());
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_end_span(
    tracer_id: u64,
    status_code: u8,
    blobs_ptr: *const u8,
    blobs_len: libc::size_t,
) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(handle) = lookup_tracer(tracer_id) else {
            return;
        };
        let data = unsafe { slice_from_raw(blobs_ptr, blobs_len) };
        let mut reader = SliceReader::new(data);
        let Ok(traceparent) = reader.read_str() else {
            return;
        };
        let Ok(error_message) = reader.read_str() else {
            return;
        };
        handle.end_span(&traceparent, status_code, error_message);
    }));
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_current_context(
    tracer_id: u64,
    user_data: *mut c_void,
    callback: TracerBytesCallback,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let handle = lookup_tracer(tracer_id).ok_or_else(|| "invalid OtelTracer handle".to_owned())?;
        let mut out = Vec::new();
        match handle.current_context() {
            Some((tp, ts)) => {
                out.push(1u8);
                push_len_str(&mut out, &tp);
                push_len_str(&mut out, &ts);
            }
            None => out.push(0u8),
        }
        Ok::<_, String>(out)
    }));

    match outcome {
        Ok(Ok(bytes)) => callback(user_data, 1, bytes.as_ptr(), bytes.len()),
        Ok(Err(msg)) => {
            let b = msg.as_bytes();
            callback(user_data, 0, b.as_ptr(), b.len());
        }
        Err(_) => {
            let msg = b"panic in temporal_blood_core_otel_tracer_current_context";
            callback(user_data, 0, msg.as_ptr(), msg.len());
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_flush(
    tracer_id: u64,
    user_data: *mut c_void,
    callback: TracerVoidCallback,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let handle = lookup_tracer(tracer_id).ok_or_else(|| "invalid OtelTracer handle".to_owned())?;
        handle.flush()
    }));

    match outcome {
        Ok(Ok(())) => callback(user_data, 1, std::ptr::null(), 0),
        Ok(Err(msg)) => {
            let b = msg.as_bytes();
            callback(user_data, 0, b.as_ptr(), b.len());
        }
        Err(_) => {
            let msg = b"panic in temporal_blood_core_otel_tracer_flush";
            callback(user_data, 0, msg.as_ptr(), msg.len());
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_close(
    tracer_id: u64,
    user_data: *mut c_void,
    callback: TracerVoidCallback,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(handle) = remove_tracer(tracer_id) else {
            return Ok(());
        };
        handle.shutdown()
    }));

    match outcome {
        Ok(Ok(())) => callback(user_data, 1, std::ptr::null(), 0),
        Ok(Err(msg)) => {
            let b = msg.as_bytes();
            callback(user_data, 0, b.as_ptr(), b.len());
        }
        Err(_) => {
            let msg = b"panic in temporal_blood_core_otel_tracer_close";
            callback(user_data, 0, msg.as_ptr(), msg.len());
        }
    }
}

/// Unconditional no-callback release for error/abandonment cleanup paths.
#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_release(tracer_id: u64) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if let Some(handle) = remove_tracer(tracer_id) {
            let _ = handle.shutdown();
        }
    }));
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_in_memory_spans(
    tracer_id: u64,
    user_data: *mut c_void,
    callback: TracerBytesCallback,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let handle = lookup_tracer(tracer_id).ok_or_else(|| "invalid OtelTracer handle".to_owned())?;
        Ok::<_, String>(handle.encode_in_memory_spans())
    }));

    match outcome {
        Ok(Ok(bytes)) => callback(user_data, 1, bytes.as_ptr(), bytes.len()),
        Ok(Err(msg)) => {
            let b = msg.as_bytes();
            callback(user_data, 0, b.as_ptr(), b.len());
        }
        Err(_) => {
            let msg = b"panic in temporal_blood_core_otel_tracer_in_memory_spans";
            callback(user_data, 0, msg.as_ptr(), msg.len());
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_otel_tracer_clear_in_memory_spans(tracer_id: u64) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if let Some(handle) = lookup_tracer(tracer_id) {
            handle.clear_in_memory_spans();
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read as _, Write as _};
    use std::net::TcpListener;

    #[test]
    fn in_memory_parent_child_linkage_and_status() {
        let tracer = OtelTracerHandle::build(
            OtelExporterKind::InMemory,
            "test-svc".to_owned(),
            String::new(),
            HashMap::new(),
        )
        .expect("build in-memory tracer");

        let (root_tp, root_ts) = tracer.start_span(
            "StartWorkflow:Order".to_owned(),
            SpanKind::Client,
            None,
            vec![("temporalWorkflowID".to_owned(), "wf-1".to_owned())],
        );
        assert!(root_tp.starts_with("00-"));
        assert_eq!(tracer.current_context(), Some((root_tp.clone(), root_ts.clone())));

        let (child_tp, child_ts) = tracer.start_span(
            "RunWorkflow:Order".to_owned(),
            SpanKind::Server,
            Some((root_tp.clone(), "vendor=1".to_owned())),
            vec![("temporalWorkflowType".to_owned(), "Order".to_owned())],
        );
        assert_eq!(child_ts, "vendor=1");
        assert_eq!(child_tp.split('-').nth(1), root_tp.split('-').nth(1));
        assert_ne!(child_tp.split('-').nth(2), root_tp.split('-').nth(2));

        tracer.end_span(&child_tp, 2, "order failed".to_owned());
        tracer.end_span(&root_tp, 1, String::new());
        assert_eq!(tracer.current_context(), None);

        tracer.flush().expect("flush");
        let spans = tracer.memory_exporter.as_ref().unwrap().snapshot();
        assert_eq!(spans.len(), 2);

        let child = spans.iter().find(|s| s.name == "RunWorkflow:Order").unwrap();
        let root = spans.iter().find(|s| s.name == "StartWorkflow:Order").unwrap();
        assert_eq!(child.trace_id, root.trace_id);
        assert_eq!(child.parent_span_id.as_deref(), Some(root.span_id.as_str()));
        assert_eq!(root.parent_span_id, None);
        assert_eq!(child.status_code, 2);
        assert_eq!(child.status_message, "order failed");
        assert_eq!(root.status_code, 1);
        assert_eq!(root.kind, 1);
        assert_eq!(child.kind, 2);

        tracer.shutdown().expect("shutdown");
    }

    #[test]
    fn malformed_parent_starts_fresh_root_and_drops_tracestate() {
        let tracer = OtelTracerHandle::build(
            OtelExporterKind::InMemory,
            "test-svc".to_owned(),
            String::new(),
            HashMap::new(),
        )
        .expect("build");

        let (tp, ts) = tracer.start_span(
            "root".to_owned(),
            SpanKind::Server,
            Some((
                "01-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-0000000000000000-01-future".to_owned(),
                "vendor=42".to_owned(),
            )),
            Vec::new(),
        );
        assert_eq!(ts, "");
        tracer.end_span(&tp, 1, String::new());

        let spans = tracer.memory_exporter.as_ref().unwrap().snapshot();
        assert_eq!(spans.len(), 1);
        assert_eq!(spans[0].parent_span_id, None);
        assert_ne!(spans[0].trace_id, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        tracer.shutdown().expect("shutdown");
    }

    #[test]
    fn registry_rejects_stale_and_bogus_ids_without_uaf() {
        let handle = OtelTracerHandle::build(
            OtelExporterKind::InMemory,
            "reg-svc".to_owned(),
            String::new(),
            HashMap::new(),
        )
        .expect("build");
        let id = register_tracer(handle).expect("register");
        assert!(lookup_tracer(id).is_some());
        assert!(lookup_tracer(0).is_none());
        assert!(lookup_tracer(u64::MAX).is_none());

        temporal_blood_core_otel_tracer_release(id);
        assert!(lookup_tracer(id).is_none());
        // Double release and stale end_span/clear are harmless no-ops.
        temporal_blood_core_otel_tracer_release(id);
        temporal_blood_core_otel_tracer_clear_in_memory_spans(id);
        temporal_blood_core_otel_tracer_end_span(id, 1, std::ptr::null(), 0);
    }

    #[test]
    fn otlp_exporters_reject_empty_endpoint() {
        let err_http = OtelTracerHandle::build(
            OtelExporterKind::OtlpHttp,
            "svc".to_owned(),
            String::new(),
            HashMap::new(),
        )
        .err()
        .expect("http empty endpoint should fail");
        assert!(err_http.contains("otlp_endpoint"));

        let err_grpc = OtelTracerHandle::build(
            OtelExporterKind::OtlpGrpc,
            "svc".to_owned(),
            String::new(),
            HashMap::new(),
        )
        .err()
        .expect("grpc empty endpoint should fail");
        assert!(err_grpc.contains("otlp_endpoint"));
    }

    #[test]
    fn otlp_grpc_supports_plaintext_and_https_tls_roots() {
        let mut headers = HashMap::new();
        headers.insert("x-api-key".to_owned(), "secret-token".to_owned());

        let grpc_plain = OtelTracerHandle::build(
            OtelExporterKind::OtlpGrpc,
            "svc-grpc".to_owned(),
            "http://127.0.0.1:4317".to_owned(),
            headers.clone(),
        )
        .expect("build plaintext OTLP gRPC tracer");
        grpc_plain.shutdown().expect("shutdown plaintext gRPC tracer");

        let grpc_tls = OtelTracerHandle::build(
            OtelExporterKind::OtlpGrpc,
            "svc-grpc-tls".to_owned(),
            "https://collector.example.com:4317".to_owned(),
            headers,
        )
        .expect("build TLS OTLP gRPC tracer");
        grpc_tls.shutdown().expect("shutdown TLS gRPC tracer");
    }

    #[test]
    fn otlp_http_exports_spans_to_loopback_collector() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback collector");
        let addr = listener.local_addr().expect("local addr");

        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept OTLP HTTP request");
            stream
                .set_read_timeout(Some(std::time::Duration::from_secs(5)))
                .expect("set timeout");
            let mut raw = Vec::new();
            let mut buf = [0u8; 4096];
            let mut header_end = None;
            let mut content_length: usize = 0;

            loop {
                let n = stream.read(&mut buf).expect("read request");
                if n == 0 {
                    break;
                }
                raw.extend_from_slice(&buf[..n]);
                if header_end.is_none() {
                    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        header_end = Some(pos + 4);
                        let headers_text = String::from_utf8_lossy(&raw[..pos]);
                        for line in headers_text.lines() {
                            if let Some((k, v)) = line.split_once(':') {
                                if k.eq_ignore_ascii_case("content-length") {
                                    content_length = v.trim().parse().unwrap_or(0);
                                }
                            }
                        }
                    }
                }
                if let Some(end) = header_end {
                    if raw.len() >= end + content_length {
                        break;
                    }
                }
            }

            stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .expect("write HTTP 200");
            let _ = stream.flush();

            let end = header_end.expect("HTTP header separator");
            let head = String::from_utf8_lossy(&raw[..end]).into_owned();
            let body = raw[end..].to_vec();
            (head, body)
        });

        let mut headers = HashMap::new();
        headers.insert("x-api-key".to_owned(), "loopback-secret".to_owned());

        let tracer = OtelTracerHandle::build(
            OtelExporterKind::OtlpHttp,
            "loopback-svc".to_owned(),
            format!("http://{addr}/v1/traces"),
            headers,
        )
        .expect("build OTLP HTTP tracer");

        let (tp, _) = tracer.start_span(
            "LoopbackExportSpan".to_owned(),
            SpanKind::Client,
            None,
            vec![("temporalWorkflowID".to_owned(), "wf-loopback".to_owned())],
        );
        tracer.end_span(&tp, 1, String::new());
        tracer.flush().expect("flush OTLP HTTP tracer");
        tracer.shutdown().expect("shutdown OTLP HTTP tracer");

        let (head, body) = server.join().expect("collector thread");
        let head_lower = head.to_ascii_lowercase();
        assert!(
            head.starts_with("POST /v1/traces HTTP/1.1"),
            "unexpected request line: {head}"
        );
        assert!(
            head_lower.contains("x-api-key: loopback-secret"),
            "missing custom auth header in: {head}"
        );
        assert!(!body.is_empty(), "expected non-empty OTLP protobuf body");
    }
}
