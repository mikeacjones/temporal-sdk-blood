//! Private in-process AWS Secrets Manager transport using `aws-sdk-secretsmanager`.
//!
//! Accepts host-resolved temporary credentials (including optional session token)
//! in a length-delimited binary buffer, performs signed HTTPS `GetSecretValue`
//! requests via `rustls` (`aws-lc-rs`) with standard regional endpoint resolution,
//! bounded retries and deadlines, and delivers raw UTF-8 `SecretString` or already
//! decoded `SecretBinary` bytes exactly once through the provided C callback.
//!
//! Security invariants:
//! - No `aws-config`, no ambient environment/file/IMDS credential or region lookup.
//! - No plaintext HTTP fallback and no production endpoint override.
//! - Fixed redacted error categories; never logs or returns credentials, secret
//!   values, raw SDK error strings, panic payloads, or raw HTTP headers.
//! - Credentials and secret byte buffers are zeroized immediately on drop / after
//!   callback execution.

use crate::{UserDataHandle, runtime::Runtime};
use aws_credential_types::Credentials;
use aws_sdk_secretsmanager::{
    config::{
        Region,
        retry::RetryConfig,
        timeout::TimeoutConfig,
    },
    operation::get_secret_value::GetSecretValueOutput,
};
use aws_smithy_async::rt::sleep::TokioSleep;
use aws_smithy_http_client::tls::{self, rustls_provider::CryptoMode};
use aws_smithy_runtime_api::{
    box_error::BoxError,
    client::{
        http::{HttpClient, HttpConnector, HttpConnectorFuture, HttpConnectorSettings, SharedHttpClient, SharedHttpConnector},
        orchestrator::HttpRequest,
        result::ConnectorError,
        runtime_components::{RuntimeComponents, RuntimeComponentsBuilder},
    },
};
use aws_smithy_types::config_bag::ConfigBag;
use futures_util::FutureExt as _;
use std::{
    fmt,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

/// Maximum accepted size of the packed 7-field request blob.
const MAX_REQUEST_BLOB_BYTES: usize = 128 * 1024;
/// Maximum number of concurrent in-flight Secrets Manager requests.
const MAX_CONCURRENT_REQUESTS: usize = 32;
/// Default connection, per-attempt, and end-to-end deadlines.
const DEFAULT_CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
const DEFAULT_ATTEMPT_TIMEOUT: Duration = Duration::from_secs(5);
const DEFAULT_OPERATION_TIMEOUT: Duration = Duration::from_secs(12);
/// Default maximum SDK retry attempts (initial attempt + up to 2 retries).
const DEFAULT_MAX_ATTEMPTS: u32 = 3;

/// Non-null sentinel passed to callbacks when delivering an empty byte slice.
static EMPTY_SLICE_SENTINEL: [u8; 1] = [0];

/// Callback delivering secret bytes (`ok == 1`) or a fixed redacted error string (`ok == 0`).
///
/// The borrowed byte slice is valid only for the duration of the callback call.
/// Returns non-zero if the receiver accepted delivery, or `0` if abandoned.
pub type SecretCallback = unsafe extern "C" fn(
    user_data: *mut libc::c_void,
    box_id: u64,
    ok: u8,
    data: *const u8,
    size: libc::size_t,
) -> u8;

/// Fixed, redacted error categories returned across FFI.
///
/// Never includes credentials, secret material, raw AWS SDK error messages,
/// panic payloads, request payloads, or response headers.
#[derive(Clone, Copy, PartialEq, Eq)]
enum SecretError {
    MalformedRequest,
    InvalidRegion,
    InvalidCredentials,
    InvalidSecretId,
    InvalidVersionSelector,
    InsecureScheme,
    #[cfg(test)]
    TlsConfig,
    RuntimeInitFailed,
    Cancelled,
    Timeout,
    RequestFailed,
    InvalidResponse,
    TaskPanicked,
    Internal,
}

impl SecretError {
    const fn as_str(self) -> &'static str {
        match self {
            Self::MalformedRequest => "invalid secret request",
            Self::InvalidRegion => "invalid aws region",
            Self::InvalidCredentials => "invalid aws credentials",
            Self::InvalidSecretId => "invalid secret id",
            Self::InvalidVersionSelector => "invalid secret version selector",
            Self::InsecureScheme => "insecure secret transport scheme",
            #[cfg(test)]
            Self::TlsConfig => "secret transport tls configuration failed",
            Self::RuntimeInitFailed => "secret transport runtime initialization failed",
            Self::Cancelled => "secret request cancelled",
            Self::Timeout => "secret request timed out",
            Self::RequestFailed => "secret retrieval failed",
            Self::InvalidResponse => "invalid secret response",
            Self::TaskPanicked => "secret transport task failed",
            Self::Internal => "secret transport internal error",
        }
    }
}

impl fmt::Display for SecretError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl fmt::Debug for SecretError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl std::error::Error for SecretError {}

#[derive(Clone, Copy, Debug)]
struct TransportTimeouts {
    connect_timeout: Duration,
    attempt_timeout: Duration,
    operation_timeout: Duration,
    max_attempts: u32,
    initial_backoff: Option<Duration>,
}

impl Default for TransportTimeouts {
    fn default() -> Self {
        Self {
            connect_timeout: DEFAULT_CONNECT_TIMEOUT,
            attempt_timeout: DEFAULT_ATTEMPT_TIMEOUT,
            operation_timeout: DEFAULT_OPERATION_TIMEOUT,
            max_attempts: DEFAULT_MAX_ATTEMPTS,
            initial_backoff: None,
        }
    }
}

/// Owned, validated request parsed from the length-delimited binary buffer.
///
/// All credential strings are wrapped in `Zeroizing<String>` so they are wiped
/// from memory on every drop path.
struct SecretInput {
    region: String,
    access_key_id: Zeroizing<String>,
    secret_access_key: Zeroizing<String>,
    session_token: Option<Zeroizing<String>>,
    secret_id: String,
    version_id: Option<String>,
    version_stage: Option<String>,
}

impl fmt::Debug for SecretInput {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SecretInput")
            .field("region", &self.region)
            .field("access_key_id", &"[REDACTED]")
            .field("secret_access_key", &"[REDACTED]")
            .field(
                "session_token",
                &self.session_token.as_ref().map(|_| "[REDACTED]"),
            )
            .field("secret_id", &"[REDACTED]")
            .field("version_id", &self.version_id.as_ref().map(|_| "[PRESENT]"))
            .field(
                "version_stage",
                &self.version_stage.as_ref().map(|_| "[PRESENT]"),
            )
            .finish()
    }
}

/// Guarantees that the C callback fires **exactly once** on every exit path,
/// including synchronous validation failures, spawn/runtime issues, cancellation,
/// timeouts, task panics, and runtime-shutdown future drops.
struct CompletionGuard {
    callback: SecretCallback,
    user_data: UserDataHandle,
    box_id: u64,
    completed: bool,
}

impl CompletionGuard {
    fn new(callback: SecretCallback, user_data: *mut libc::c_void, box_id: u64) -> Self {
        Self {
            callback,
            user_data: UserDataHandle(user_data),
            box_id,
            completed: false,
        }
    }

    fn finish_ok(mut self, bytes: Zeroizing<Vec<u8>>) -> bool {
        self.completed = true;
        let ptr = if bytes.is_empty() {
            EMPTY_SLICE_SENTINEL.as_ptr()
        } else {
            bytes.as_ptr()
        };
        let delivered = unsafe { (self.callback)(self.user_data.0, self.box_id, 1, ptr, bytes.len()) };
        drop(bytes);
        delivered != 0
    }

    fn finish_err(mut self, err: SecretError) -> bool {
        self.completed = true;
        let msg = err.as_str().as_bytes();
        let delivered =
            unsafe { (self.callback)(self.user_data.0, self.box_id, 0, msg.as_ptr(), msg.len()) };
        delivered != 0
    }
}

impl Drop for CompletionGuard {
    fn drop(&mut self) {
        if !self.completed {
            self.completed = true;
            let msg = SecretError::TaskPanicked.as_str().as_bytes();
            let _ = unsafe {
                (self.callback)(self.user_data.0, self.box_id, 0, msg.as_ptr(), msg.len())
            };
        }
    }
}

/// HTTP connector wrapper that unconditionally rejects non-`https://` URIs.
#[derive(Debug)]
struct HttpsOnlyConnector(SharedHttpConnector);

impl HttpConnector for HttpsOnlyConnector {
    fn call(&self, request: HttpRequest) -> HttpConnectorFuture {
        let is_https = request
            .uri()
            .parse::<http::Uri>()
            .ok()
            .and_then(|uri| uri.scheme_str().map(|scheme| scheme.eq_ignore_ascii_case("https")))
            .unwrap_or(false);
        if !is_https {
            return HttpConnectorFuture::ready(Err(ConnectorError::user(Box::new(
                SecretError::InsecureScheme,
            ))));
        }
        self.0.call(request)
    }
}

/// HTTP client wrapper enforcing HTTPS-only transport on every connector instance.
#[derive(Debug)]
struct HttpsOnlyHttpClient(SharedHttpClient);

impl HttpClient for HttpsOnlyHttpClient {
    fn http_connector(
        &self,
        settings: &HttpConnectorSettings,
        components: &RuntimeComponents,
    ) -> SharedHttpConnector {
        SharedHttpConnector::new(HttpsOnlyConnector(
            self.0.http_connector(settings, components),
        ))
    }

    fn validate_base_client_config(
        &self,
        runtime_components: &RuntimeComponentsBuilder,
        cfg: &ConfigBag,
    ) -> Result<(), BoxError> {
        self.0.validate_base_client_config(runtime_components, cfg)
    }

    fn validate_final_config(
        &self,
        runtime_components: &RuntimeComponents,
        cfg: &ConfigBag,
    ) -> Result<(), BoxError> {
        self.0.validate_final_config(runtime_components, cfg)
    }
}

fn build_production_http_client() -> SharedHttpClient {
    let inner = aws_smithy_http_client::Builder::new()
        .tls_provider(tls::Provider::Rustls(CryptoMode::AwsLc))
        .build_https();
    SharedHttpClient::new(HttpsOnlyHttpClient(inner))
}

fn secrets_runtime() -> Result<&'static tokio::runtime::Runtime, SecretError> {
    static SECRETS_RUNTIME: OnceLock<Result<tokio::runtime::Runtime, SecretError>> =
        OnceLock::new();
    match SECRETS_RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .max_blocking_threads(4)
            .enable_all()
            .thread_name("temporal-blood-secrets")
            .build()
            .map_err(|_| SecretError::RuntimeInitFailed)
    }) {
        Ok(rt) => Ok(rt),
        Err(err) => Err(*err),
    }
}

fn in_flight_semaphore() -> Arc<Semaphore> {
    static IN_FLIGHT_SEMAPHORE: OnceLock<Arc<Semaphore>> = OnceLock::new();
    IN_FLIGHT_SEMAPHORE
        .get_or_init(|| Arc::new(Semaphore::new(MAX_CONCURRENT_REQUESTS)))
        .clone()
}

fn read_len_str<'a>(input: &'a [u8], pos: &mut usize) -> Result<&'a str, SecretError> {
    let remaining = input.len().checked_sub(*pos).ok_or(SecretError::MalformedRequest)?;
    if remaining < 4 {
        return Err(SecretError::MalformedRequest);
    }
    let len = u32::from_le_bytes([
        input[*pos],
        input[*pos + 1],
        input[*pos + 2],
        input[*pos + 3],
    ]) as usize;
    *pos += 4;
    let remaining_after_len = input
        .len()
        .checked_sub(*pos)
        .ok_or(SecretError::MalformedRequest)?;
    if len > remaining_after_len {
        return Err(SecretError::MalformedRequest);
    }
    let slice = &input[*pos..*pos + len];
    *pos += len;
    std::str::from_utf8(slice).map_err(|_| SecretError::MalformedRequest)
}

fn has_control_chars(value: &str) -> bool {
    value.bytes().any(|b| b < 0x20 || b == 0x7f)
}

fn has_control_or_whitespace(value: &str) -> bool {
    value
        .bytes()
        .any(|b| b <= 0x20 || b == 0x7f)
}

/// Strictly validates AWS region identifiers (e.g. `us-east-1`, `us-gov-west-1`,
/// `eu-central-2`, `cn-north-1`, `us-iso-east-1`).
fn validate_region(region: &str) -> Result<(), SecretError> {
    let bytes = region.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return Err(SecretError::InvalidRegion);
    }
    if !bytes[0].is_ascii_lowercase() {
        return Err(SecretError::InvalidRegion);
    }
    if !bytes[bytes.len() - 1].is_ascii_lowercase() && !bytes[bytes.len() - 1].is_ascii_digit() {
        return Err(SecretError::InvalidRegion);
    }
    let mut saw_hyphen = false;
    let mut prev_hyphen = false;
    for &b in bytes {
        if b == b'-' {
            if prev_hyphen {
                return Err(SecretError::InvalidRegion);
            }
            saw_hyphen = true;
            prev_hyphen = true;
        } else if b.is_ascii_lowercase() || b.is_ascii_digit() {
            prev_hyphen = false;
        } else {
            return Err(SecretError::InvalidRegion);
        }
    }
    if !saw_hyphen {
        return Err(SecretError::InvalidRegion);
    }
    Ok(())
}

/// Parses and validates the 7-field length-delimited binary request buffer:
/// 1. region (required, strict ASCII)
/// 2. access_key_id (required)
/// 3. secret_access_key (required)
/// 4. session_token (optional; empty means absent)
/// 5. secret_id (required)
/// 6. version_id (optional; empty means absent)
/// 7. version_stage (optional; empty means absent)
fn parse_request(input: &[u8]) -> Result<SecretInput, SecretError> {
    if input.len() > MAX_REQUEST_BLOB_BYTES {
        return Err(SecretError::MalformedRequest);
    }

    let mut pos = 0;
    let region = read_len_str(input, &mut pos)?;
    let access_key_id = read_len_str(input, &mut pos)?;
    let secret_access_key = read_len_str(input, &mut pos)?;
    let session_token = read_len_str(input, &mut pos)?;
    let secret_id = read_len_str(input, &mut pos)?;
    let version_id = read_len_str(input, &mut pos)?;
    let version_stage = read_len_str(input, &mut pos)?;

    if pos != input.len() {
        return Err(SecretError::MalformedRequest);
    }

    validate_region(region)?;

    if access_key_id.is_empty()
        || has_control_or_whitespace(access_key_id)
        || secret_access_key.is_empty()
        || has_control_or_whitespace(secret_access_key)
        || (!session_token.is_empty() && has_control_or_whitespace(session_token))
    {
        return Err(SecretError::InvalidCredentials);
    }

    if secret_id.is_empty() || has_control_chars(secret_id) {
        return Err(SecretError::InvalidSecretId);
    }

    if (!version_id.is_empty() && has_control_chars(version_id))
        || (!version_stage.is_empty() && has_control_chars(version_stage))
    {
        return Err(SecretError::InvalidVersionSelector);
    }

    Ok(SecretInput {
        region: region.to_owned(),
        access_key_id: Zeroizing::new(access_key_id.to_owned()),
        secret_access_key: Zeroizing::new(secret_access_key.to_owned()),
        session_token: if session_token.is_empty() {
            None
        } else {
            Some(Zeroizing::new(session_token.to_owned()))
        },
        secret_id: secret_id.to_owned(),
        version_id: if version_id.is_empty() {
            None
        } else {
            Some(version_id.to_owned())
        },
        version_stage: if version_stage.is_empty() {
            None
        } else {
            Some(version_stage.to_owned())
        },
    })
}

fn base_config_builder(
    input: &SecretInput,
    http_client: SharedHttpClient,
    timeouts: TransportTimeouts,
) -> aws_sdk_secretsmanager::config::Builder {
    let credentials = Credentials::new(
        input.access_key_id.as_str(),
        input.secret_access_key.as_str(),
        input.session_token.as_ref().map(|s| s.as_str().to_owned()),
        None,
        "temporal-blood",
    );
    let mut retry_config = RetryConfig::standard().with_max_attempts(timeouts.max_attempts);
    if let Some(backoff) = timeouts.initial_backoff {
        retry_config = retry_config.with_initial_backoff(backoff);
    }
    let timeout_config = TimeoutConfig::builder()
        .connect_timeout(timeouts.connect_timeout)
        .operation_attempt_timeout(timeouts.attempt_timeout)
        .operation_timeout(timeouts.operation_timeout)
        .build();

    aws_sdk_secretsmanager::Config::builder()
        .behavior_version_latest()
        .region(Region::new(input.region.clone()))
        .credentials_provider(credentials)
        .http_client(http_client)
        .sleep_impl(TokioSleep::new())
        .retry_config(retry_config)
        .timeout_config(timeout_config)
}

fn build_client(
    input: &SecretInput,
    timeouts: TransportTimeouts,
) -> aws_sdk_secretsmanager::Client {
    let config = base_config_builder(input, build_production_http_client(), timeouts).build();
    aws_sdk_secretsmanager::Client::from_conf(config)
}

fn decode_output(output: GetSecretValueOutput) -> Result<Zeroizing<Vec<u8>>, SecretError> {
    match (output.secret_string, output.secret_binary) {
        (Some(secret_str), None) => Ok(Zeroizing::new(secret_str.into_bytes())),
        (None, Some(secret_bin)) => Ok(Zeroizing::new(secret_bin.into_inner())),
        (Some(secret_str), Some(secret_bin)) => {
            // Wipe both ambiguous secret variants before reporting the protocol error.
            let _ = Zeroizing::new(secret_str.into_bytes());
            let _ = Zeroizing::new(secret_bin.into_inner());
            Err(SecretError::InvalidResponse)
        }
        (None, None) => Err(SecretError::InvalidResponse),
    }
}

async fn fetch_secret(
    client: &aws_sdk_secretsmanager::Client,
    input: &SecretInput,
) -> Result<Zeroizing<Vec<u8>>, SecretError> {
    let output = client
        .get_secret_value()
        .secret_id(&input.secret_id)
        .set_version_id(input.version_id.clone())
        .set_version_stage(input.version_stage.clone())
        .send()
        .await
        .map_err(|err| match err {
            aws_sdk_secretsmanager::error::SdkError::TimeoutError(_) => SecretError::Timeout,
            _ => SecretError::RequestFailed,
        })?;
    decode_output(output)
}

async fn execute_secret_fetch(
    client: aws_sdk_secretsmanager::Client,
    input: SecretInput,
    cancel_token: Option<CancellationToken>,
    timeouts: TransportTimeouts,
) -> Result<Zeroizing<Vec<u8>>, SecretError> {
    if cancel_token.as_ref().is_some_and(|t| t.is_cancelled()) {
        return Err(SecretError::Cancelled);
    }

    let semaphore = in_flight_semaphore();
    let work = async move {
        let _permit = semaphore
            .acquire_owned()
            .await
            .map_err(|_| SecretError::Internal)?;
        fetch_secret(&client, &input).await
    };

    let timed = tokio::time::timeout(timeouts.operation_timeout, work);
    match cancel_token {
        Some(token) => {
            tokio::select! {
                _ = token.cancelled() => Err(SecretError::Cancelled),
                res = timed => res.unwrap_or(Err(SecretError::Timeout)),
            }
        }
        None => timed.await.unwrap_or(Err(SecretError::Timeout)),
    }
}

/// Private Rust same-crate AWS Secrets Manager extension exported by
/// `libtemporalio_sdk_core_c_bridge.a`.
///
/// - When `runtime` is non-null, spawns onto that runtime's Tokio handle.
/// - When `runtime` is null, spawns onto a dedicated lazy bounded Tokio runtime.
/// - Clones `(*cancel).token` synchronously before returning across FFI.
/// - Guarantees `callback` is invoked **exactly once** on every exit path.
/// - `blobs_ptr` is read synchronously before returning across FFI.
///
/// # Safety
/// - If `blobs_len > 0`, `blobs_ptr` must be valid for reads of `blobs_len` bytes.
/// - If `runtime` is non-null, it must point to a valid live `Runtime` through this call.
/// - If `cancel` is non-null, it must point to a valid live `CancellationToken` through this call.
/// - `callback` must be safe to invoke from a Tokio worker thread or synchronously on the caller thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn temporal_blood_core_get_secret(
    runtime: *mut Runtime,
    blobs_ptr: *const u8,
    blobs_len: usize,
    cancel: *const crate::CancellationToken,
    box_id: u64,
    user_data: *mut libc::c_void,
    callback: Option<SecretCallback>,
) {
    let Some(callback) = callback else {
        return;
    };
    let guard = CompletionGuard::new(callback, user_data, box_id);

    if blobs_len > 0 && blobs_ptr.is_null() {
        guard.finish_err(SecretError::MalformedRequest);
        return;
    }

    let raw_slice = if blobs_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(blobs_ptr, blobs_len) }
    };

    let input = match parse_request(raw_slice) {
        Ok(parsed) => parsed,
        Err(err) => {
            guard.finish_err(err);
            return;
        }
    };

    let cancel_token = unsafe { cancel.as_ref() }.map(|tok| tok.token.clone());
    if cancel_token.as_ref().is_some_and(|t| t.is_cancelled()) {
        guard.finish_err(SecretError::Cancelled);
        return;
    }

    let handle = if let Some(rt) = unsafe { runtime.as_ref() } {
        rt.core.tokio_handle().clone()
    } else {
        match secrets_runtime() {
            Ok(rt) => rt.handle().clone(),
            Err(err) => {
                guard.finish_err(err);
                return;
            }
        }
    };

    let timeouts = TransportTimeouts::default();

    handle.spawn(async move {
        let outcome = std::panic::AssertUnwindSafe(async move {
            let client = build_client(&input, timeouts);
            execute_secret_fetch(client, input, cancel_token, timeouts).await
        })
        .catch_unwind()
        .await;

        match outcome {
            Ok(Ok(bytes)) => {
                let _ = guard.finish_ok(bytes);
            }
            Ok(Err(err)) => {
                let _ = guard.finish_err(err);
            }
            Err(_) => {
                let _ = guard.finish_err(SecretError::TaskPanicked);
            }
        }
    });
}

#[cfg(test)]
#[path = "secrets_tests.rs"]
mod tests;
