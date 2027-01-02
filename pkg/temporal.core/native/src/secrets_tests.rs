use super::*;
use aws_smithy_http_client::{
    test_util::{CaptureRequestReceiver, capture_request},
    tls::TrustStore,
};
use aws_smithy_types::{Blob, body::SdkBody};
use bytes::Bytes;
use http_body_util::Full;
use hyper::{Request as HyperRequest, Response as HyperResponse, server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject as _};
use std::{
    convert::Infallible,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio::{net::TcpListener, sync::Notify};
use tokio_rustls::TlsAcceptor;

// Deterministic ECDSA P-256 (ecdsa-with-SHA256) X.509 v3 test fixtures matching
// `tls_policy_tests.rs` (validity 2027-01-01T12:07:28Z .. 2036-12-29T12:07:28Z).
const CA_A_PEM: &[u8] = b"\
-----BEGIN CERTIFICATE-----
MIIBbDCCARGgAwIBAgIJAKzp5vmR/W+GMAoGCCqGSM49BAMCMBkxFzAVBgNVBAMM
DlRlc3QgUm9vdCBDQSBBMB4XDTI3MDEwMTEyMDcyOFoXDTQwMDkwOTEyMDcyOFow
GTEXMBUGA1UEAwwOVGVzdCBSb290IENBIEEwWTATBgcqhkjOPQIBBggqhkjOPQMB
BwNCAAS0IpQVR5LlYVe7bNMET3o97kMyUqQNIiPpDEK7gS66rxmaiFK10Mx55Dov
UNBcT3PUIaBbVROtC2jszi02NpBLo0IwQDAPBgNVHRMBAf8EBTADAQH/MA4GA1Ud
DwEB/wQEAwIBBjAdBgNVHQ4EFgQUTIIwMm+o9FoXQfZ84q9KQwy+JfkwCgYIKoZI
zj0EAwIDSQAwRgIhAITsM6Vnjf18/dCAWubDIegwjIy7BvyhRvhXOYiQ1pZNAiEA
9aQFowEnccFyB3jZLDx2kkHFlmQ+XrHxezPWduzXRE8=
-----END CERTIFICATE-----
";

const CA_B_PEM: &[u8] = b"\
-----BEGIN CERTIFICATE-----
MIIBajCCARGgAwIBAgIJAKXt6Mc5fOeHMAoGCCqGSM49BAMCMBkxFzAVBgNVBAMM
DlRlc3QgUm9vdCBDQSBCMB4XDTI3MDEwMTEyMDcyOFoXDTQwMDkwOTEyMDcyOFow
GTEXMBUGA1UEAwwOVGVzdCBSb290IENBIEIwWTATBgcqhkjOPQIBBggqhkjOPQMB
BwNCAAQ7UYEilTU4vzDglngJXjFKgJhS/MwytvM/Lnhd6kN/HSWL7x8eqyIsAI3u
4iZr4ShWL57048HpP7AqqI3m3N0qo0IwQDAPBgNVHRMBAf8EBTADAQH/MA4GA1Ud
DwEB/wQEAwIBBjAdBgNVHQ4EFgQURSTBwmJqQ2BDcRBXzOvtwSDnNNQwCgYIKoZI
zj0EAwIDRwAwRAIgfUTu5ouUYvrpAKdrBy72ywm6c38cmTo/JEspF57AEx4CIE57
go6N1rhtiocdG/ac9r2X4mW+FE3P3yUIcWdulb6d
-----END CERTIFICATE-----
";

// Signed by CA_A_PEM.
// SANs: DNS:primary.example.com, DNS:secondary.example.com, DNS:*.wild.example.com,
//       IP:127.0.0.1, IP:::1
const LEAF_MULTI_SAN_PEM: &[u8] = b"\
-----BEGIN CERTIFICATE-----
MIIByDCCAW6gAwIBAgIJAJInMlPksXYlMAoGCCqGSM49BAMCMBkxFzAVBgNVBAMM
DlRlc3QgUm9vdCBDQSBBMB4XDTI3MDEwMTEyMDcyOFoXDTM2MTIyOTEyMDcyOFow
HjEcMBoGA1UEAwwTcHJpbWFyeS5leGFtcGxlLmNvbTBZMBMGByqGSM49AgEGCCqG
SM49AwEHA0IABNe23zNFiJhFpT4TVCzkaqGSr0UZoB/BpKp+PoX2bYCSZyes8wJ0
4F+B3qAGfMJ3091QPCjuAgNvJ2o6cJAmNKOjgZkwgZYwDAYDVR0TAQH/BAIwADAO
BgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwYQYDVR0RBFowWIIT
cHJpbWFyeS5leGFtcGxlLmNvbYIVc2Vjb25kYXJ5LmV4YW1wbGUuY29tghIqLndp
bGQuZXhhbXBsZS5jb22HBH8AAAGHEAAAAAAAAAAAAAAAAAAAAAEwCgYIKoZIzj0E
AwIDSAAwRQIhAPub04/f+FnEnbSAtE5X4Je3Nusib6ZXz0uNHKfapW8PAiAN4kHB
e8Zr6fkS8ODhEfcuHktmd5v3TJl8zZ+s/8C99g==
-----END CERTIFICATE-----
";

const LEAF_MULTI_SAN_KEY_PKCS8_DER: &[u8] = &[
    0x30, 0x81, 0x87, 0x02, 0x01, 0x00, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86,
    0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d,
    0x03, 0x01, 0x07, 0x04, 0x6d, 0x30, 0x6b, 0x02, 0x01, 0x01, 0x04, 0x20,
    0xd0, 0xb2, 0x68, 0xa1, 0x14, 0x4f, 0x57, 0x0b, 0xda, 0xed, 0x16, 0x2e,
    0x18, 0x17, 0xa0, 0x3a, 0x9b, 0x36, 0x09, 0x21, 0xbf, 0xcd, 0x9b, 0x04,
    0x1c, 0x3d, 0x3d, 0x71, 0x14, 0xe6, 0xbc, 0x18, 0xa1, 0x44, 0x03, 0x42,
    0x00, 0x04, 0xd7, 0xb6, 0xdf, 0x33, 0x45, 0x88, 0x98, 0x45, 0xa5, 0x3e,
    0x13, 0x54, 0x2c, 0xe4, 0x6a, 0xa1, 0x92, 0xaf, 0x45, 0x19, 0xa0, 0x1f,
    0xc1, 0xa4, 0xaa, 0x7e, 0x3e, 0x85, 0xf6, 0x6d, 0x80, 0x92, 0x67, 0x27,
    0xac, 0xf3, 0x02, 0x74, 0xe0, 0x5f, 0x81, 0xde, 0xa0, 0x06, 0x7c, 0xc2,
    0x77, 0xd3, 0xdd, 0x50, 0x3c, 0x28, 0xee, 0x02, 0x03, 0x6f, 0x27, 0x6a,
    0x3a, 0x70, 0x90, 0x26, 0x34, 0xa3,
];

const TEST_ACCESS_KEY: &str = concat!("AKIA", "IOSFODNN7EXAMPLE");
const TEST_SECRET_KEY: &str = concat!("wJalrXUtnFEMI/K7MDENG/", "bPxRfiCYEXAMPLEKEY");
const TEST_SESSION_TOKEN: &str = "FwoGZXIvYXdzEBYaDTestSessionToken";

static ENV_MUTEX: Mutex<()> = Mutex::new(());

fn pack_request(fields: [&str; 7]) -> Vec<u8> {
    let mut out = Vec::new();
    for field in fields {
        out.extend_from_slice(&(field.len() as u32).to_le_bytes());
        out.extend_from_slice(field.as_bytes());
    }
    out
}

fn sample_input(region: &str, session_token: Option<&str>) -> SecretInput {
    SecretInput {
        region: region.to_owned(),
        access_key_id: Zeroizing::new(TEST_ACCESS_KEY.to_owned()),
        secret_access_key: Zeroizing::new(TEST_SECRET_KEY.to_owned()),
        session_token: session_token.map(|s| Zeroizing::new(s.to_owned())),
        secret_id: "prod/temporal/secret".to_owned(),
        version_id: Some("ver-123".to_owned()),
        version_stage: Some("AWSCURRENT".to_owned()),
    }
}

fn build_test_http_client(ca_pem: &[u8]) -> Result<SharedHttpClient, SecretError> {
    let parsed: Vec<CertificateDer<'static>> = CertificateDer::pem_slice_iter(ca_pem)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| SecretError::TlsConfig)?;
    if parsed.is_empty() {
        return Err(SecretError::TlsConfig);
    }
    let mut roots = rustls::RootCertStore::empty();
    for cert in parsed {
        roots.add(cert).map_err(|_| SecretError::TlsConfig)?;
    }
    let trust_store = TrustStore::empty().with_pem_certificate(ca_pem.to_vec());
    let tls_context = tls::TlsContext::builder()
        .with_trust_store(trust_store)
        .build()
        .map_err(|_| SecretError::TlsConfig)?;
    let inner = aws_smithy_http_client::Builder::new()
        .tls_provider(tls::Provider::Rustls(CryptoMode::AwsLc))
        .tls_context(tls_context)
        .build_https();
    Ok(SharedHttpClient::new(HttpsOnlyHttpClient(inner)))
}

fn build_test_client(
    input: &SecretInput,
    http_client: SharedHttpClient,
    timeouts: TransportTimeouts,
    endpoint_url: Option<&str>,
) -> aws_sdk_secretsmanager::Client {
    let mut builder = base_config_builder(input, http_client, timeouts);
    if let Some(url) = endpoint_url {
        builder = builder.endpoint_url(url);
    }
    aws_sdk_secretsmanager::Client::from_conf(builder.build())
}

fn make_tls_acceptor() -> TlsAcceptor {
    let cert = CertificateDer::from_pem_slice(LEAF_MULTI_SAN_PEM).expect("valid leaf cert PEM");
    let key = PrivateKeyDer::try_from(LEAF_MULTI_SAN_KEY_PKCS8_DER.to_vec())
        .expect("valid PKCS#8 private key DER");
    let config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .expect("valid TLS protocol versions")
    .with_no_client_auth()
    .with_single_cert(vec![cert], key)
    .expect("valid server cert and key");
    TlsAcceptor::from(Arc::new(config))
}

async fn start_https_server<F, Fut>(handler: F) -> (String, Arc<AtomicUsize>, tokio::task::JoinHandle<()>)
where
    F: Fn(HyperRequest<hyper::body::Incoming>) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = HyperResponse<Full<Bytes>>> + Send + 'static,
{
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind loopback");
    let addr = listener.local_addr().expect("local addr");
    let acceptor = make_tls_acceptor();
    let handler = Arc::new(handler);
    let hits = Arc::new(AtomicUsize::new(0));
    let hits_bg = hits.clone();

    let task = tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            let acceptor = acceptor.clone();
            let handler = handler.clone();
            let hits_conn = hits_bg.clone();
            tokio::spawn(async move {
                let Ok(tls_stream) = acceptor.accept(stream).await else {
                    return;
                };
                let service = service_fn(move |req| {
                    hits_conn.fetch_add(1, Ordering::SeqCst);
                    let fut = handler(req);
                    async move { Ok::<_, Infallible>(fut.await) }
                });
                let _ = http1::Builder::new()
                    .serve_connection(TokioIo::new(tls_stream), service)
                    .await;
            });
        }
    });

    (format!("https://127.0.0.1:{}", addr.port()), hits, task)
}

fn make_capture_client(
    response_body: String,
    status: u16,
) -> (SharedHttpClient, CaptureRequestReceiver) {
    let response = http::Response::builder()
        .status(status)
        .header("content-type", "application/x-amz-json-1.1")
        .body(SdkBody::from(response_body))
        .expect("valid mock response");
    let (http_client, capture) = capture_request(Some(response));
    (
        SharedHttpClient::new(HttpsOnlyHttpClient(SharedHttpClient::new(http_client))),
        capture,
    )
}

#[derive(Debug)]
struct SequenceHttpClient {
    responses: Arc<Mutex<Vec<(u16, String)>>>,
    attempts: Arc<AtomicUsize>,
    seen_targets: Arc<Mutex<Vec<String>>>,
}

impl HttpClient for SequenceHttpClient {
    fn http_connector(
        &self,
        _settings: &HttpConnectorSettings,
        _components: &RuntimeComponents,
    ) -> SharedHttpConnector {
        SharedHttpConnector::new(SequenceConnector {
            responses: self.responses.clone(),
            attempts: self.attempts.clone(),
            seen_targets: self.seen_targets.clone(),
        })
    }
}

#[derive(Debug)]
struct SequenceConnector {
    responses: Arc<Mutex<Vec<(u16, String)>>>,
    attempts: Arc<AtomicUsize>,
    seen_targets: Arc<Mutex<Vec<String>>>,
}

impl HttpConnector for SequenceConnector {
    fn call(&self, request: HttpRequest) -> HttpConnectorFuture {
        self.attempts.fetch_add(1, Ordering::SeqCst);
        if let Some(target) = request.headers().get("x-amz-target") {
            self.seen_targets
                .lock()
                .expect("lock")
                .push(target.to_owned());
        }
        let (status, body) = {
            let mut guard = self.responses.lock().expect("lock");
            if guard.is_empty() {
                (500, r#"{"__type":"InternalServiceError","message":"exhausted"}"#.to_owned())
            } else {
                guard.remove(0)
            }
        };
        let response = http::Response::builder()
            .status(status)
            .header("content-type", "application/x-amz-json-1.1")
            .body(SdkBody::from(body))
            .expect("valid response");
        HttpConnectorFuture::ready(Ok(response.try_into().expect("smithy response")))
    }
}

fn secret_string_json(secret: &str) -> String {
    serde_json::json!({ "SecretString": secret }).to_string()
}

fn secret_binary_json(raw: &[u8]) -> String {
    let encoded = aws_smithy_types::base64::encode(raw);
    serde_json::json!({ "SecretBinary": encoded }).to_string()
}

fn fast_timeouts() -> TransportTimeouts {
    TransportTimeouts {
        connect_timeout: Duration::from_secs(2),
        attempt_timeout: Duration::from_secs(2),
        operation_timeout: Duration::from_secs(4),
        max_attempts: 3,
        initial_backoff: Some(Duration::from_millis(10)),
    }
}

#[test]
fn parse_request_accepts_valid_with_and_without_session_token() {
    let blob_with_tok = pack_request([
        "us-east-1",
        TEST_ACCESS_KEY,
        TEST_SECRET_KEY,
        TEST_SESSION_TOKEN,
        "prod/db/pass",
        "vid-1",
        "AWSCURRENT",
    ]);
    let parsed = parse_request(&blob_with_tok).expect("valid request");
    assert_eq!(parsed.region, "us-east-1");
    assert_eq!(parsed.access_key_id.as_str(), TEST_ACCESS_KEY);
    assert_eq!(parsed.secret_access_key.as_str(), TEST_SECRET_KEY);
    assert_eq!(
        parsed.session_token.as_deref().map(String::as_str),
        Some(TEST_SESSION_TOKEN)
    );
    assert_eq!(parsed.secret_id, "prod/db/pass");
    assert_eq!(parsed.version_id.as_deref(), Some("vid-1"));
    assert_eq!(parsed.version_stage.as_deref(), Some("AWSCURRENT"));

    let blob_no_tok = pack_request([
        "us-gov-west-1",
        TEST_ACCESS_KEY,
        TEST_SECRET_KEY,
        "",
        "arn:aws-us-gov:secretsmanager:us-gov-west-1:123456789012:secret:app",
        "",
        "",
    ]);
    let parsed = parse_request(&blob_no_tok).expect("valid request without optional fields");
    assert_eq!(parsed.region, "us-gov-west-1");
    assert!(parsed.session_token.is_none());
    assert!(parsed.version_id.is_none());
    assert!(parsed.version_stage.is_none());
}

#[test]
fn parse_request_rejects_malformed_inputs_and_bad_regions() {
    assert_eq!(parse_request(&[]).unwrap_err(), SecretError::MalformedRequest);
    assert_eq!(
        parse_request(&[0x05, 0x00, 0x00, 0x00, b'a']).unwrap_err(),
        SecretError::MalformedRequest
    );

    let mut trailing = pack_request([
        "us-east-1",
        TEST_ACCESS_KEY,
        TEST_SECRET_KEY,
        "",
        "secret",
        "",
        "",
    ]);
    trailing.push(0);
    assert_eq!(
        parse_request(&trailing).unwrap_err(),
        SecretError::MalformedRequest
    );

    let oversized = vec![0u8; MAX_REQUEST_BLOB_BYTES + 1];
    assert_eq!(
        parse_request(&oversized).unwrap_err(),
        SecretError::MalformedRequest
    );

    let mut invalid_utf8 = Vec::new();
    invalid_utf8.extend_from_slice(&2u32.to_le_bytes());
    invalid_utf8.extend_from_slice(&[0xff, 0xfe]);
    for _ in 0..6 {
        invalid_utf8.extend_from_slice(&0u32.to_le_bytes());
    }
    assert_eq!(
        parse_request(&invalid_utf8).unwrap_err(),
        SecretError::MalformedRequest
    );

    for bad_region in [
        "",
        "US-EAST-1",
        "useast1",
        "-us-east-1",
        "us-east-1-",
        "us--east-1",
        "1us-east-1",
        "us-east-1/evil",
        "us-east-1:443",
        "us-east-1.attacker.invalid",
        "us east-1",
    ] {
        let blob = pack_request([
            bad_region,
            TEST_ACCESS_KEY,
            TEST_SECRET_KEY,
            "",
            "secret",
            "",
            "",
        ]);
        assert_eq!(
            parse_request(&blob).unwrap_err(),
            SecretError::InvalidRegion,
            "region {bad_region:?} should be rejected"
        );
    }

    let long_region = format!("us-{}", "a".repeat(65));
    let blob = pack_request([
        &long_region,
        TEST_ACCESS_KEY,
        TEST_SECRET_KEY,
        "",
        "secret",
        "",
        "",
    ]);
    assert_eq!(
        parse_request(&blob).unwrap_err(),
        SecretError::InvalidRegion
    );

    let blank_key = pack_request(["us-east-1", "", TEST_SECRET_KEY, "", "secret", "", ""]);
    assert_eq!(
        parse_request(&blank_key).unwrap_err(),
        SecretError::InvalidCredentials
    );
    let space_secret = pack_request(["us-east-1", TEST_ACCESS_KEY, "bad secret", "", "secret", "", ""]);
    assert_eq!(
        parse_request(&space_secret).unwrap_err(),
        SecretError::InvalidCredentials
    );
    let blank_id = pack_request(["us-east-1", TEST_ACCESS_KEY, TEST_SECRET_KEY, "", "", "", ""]);
    assert_eq!(
        parse_request(&blank_id).unwrap_err(),
        SecretError::InvalidSecretId
    );
    let nul_version = pack_request([
        "us-east-1",
        TEST_ACCESS_KEY,
        TEST_SECRET_KEY,
        "",
        "secret",
        "v1\0bad",
        "",
    ]);
    assert_eq!(
        parse_request(&nul_version).unwrap_err(),
        SecretError::InvalidVersionSelector
    );
}

#[test]
fn debug_formatting_redacts_credentials_and_secret_id() {
    let input = sample_input("us-east-1", Some(TEST_SESSION_TOKEN));
    let dbg = format!("{input:?}");
    assert!(!dbg.contains(TEST_ACCESS_KEY));
    assert!(!dbg.contains(TEST_SECRET_KEY));
    assert!(!dbg.contains(TEST_SESSION_TOKEN));
    assert!(!dbg.contains("prod/temporal/secret"));
    assert!(dbg.contains("[REDACTED]"));
}

#[test]
fn decode_output_accepts_single_variant_and_rejects_both_or_neither() {
    let str_out = GetSecretValueOutput::builder()
        .secret_string("super-secret-utf8")
        .build();
    let got = decode_output(str_out).expect("SecretString ok");
    assert_eq!(got.as_slice(), b"super-secret-utf8");

    let raw_bin = vec![0x00u8, 0xff, 0x80, b'A', 0x00, 0xfe];
    let bin_out = GetSecretValueOutput::builder()
        .secret_binary(Blob::new(raw_bin.clone()))
        .build();
    let got = decode_output(bin_out).expect("SecretBinary ok");
    assert_eq!(got.as_slice(), raw_bin.as_slice());

    let both_out = GetSecretValueOutput::builder()
        .secret_string("text")
        .secret_binary(Blob::new(b"bytes".to_vec()))
        .build();
    assert_eq!(decode_output(both_out).unwrap_err(), SecretError::InvalidResponse);

    let neither_out = GetSecretValueOutput::builder().build();
    assert_eq!(
        decode_output(neither_out).unwrap_err(),
        SecretError::InvalidResponse
    );
}

#[tokio::test]
async fn capture_stub_verifies_sigv4_target_host_json_and_session_token_variation() {
    let body = secret_string_json("value-1");

    // With session token.
    let (http_client, capture) = make_capture_client(body.clone(), 200);
    let input = sample_input("eu-central-2", Some(TEST_SESSION_TOKEN));
    let client = build_test_client(&input, http_client, fast_timeouts(), None);
    let got = fetch_secret(&client, &input).await.expect("capture ok");
    assert_eq!(got.as_slice(), b"value-1");

    let req = capture.expect_request();
    assert_eq!(req.method(), "POST");
    assert_eq!(
        req.uri(),
        "https://secretsmanager.eu-central-2.amazonaws.com/"
    );
    assert_eq!(
        req.headers().get("x-amz-target"),
        Some("secretsmanager.GetSecretValue")
    );
    assert_eq!(
        req.headers().get("x-amz-security-token"),
        Some(TEST_SESSION_TOKEN)
    );
    let auth = req
        .headers()
        .get("authorization")
        .expect("authorization header");
    assert!(
        auth.starts_with(&format!("AWS4-HMAC-SHA256 Credential={TEST_ACCESS_KEY}/")),
        "unexpected auth header: {auth}"
    );
    assert!(
        auth.contains("/eu-central-2/secretsmanager/aws4_request"),
        "missing SigV4 scope in auth header: {auth}"
    );
    assert!(
        auth.contains("x-amz-security-token"),
        "session token must be signed when present: {auth}"
    );

    let req_json: serde_json::Value =
        serde_json::from_slice(req.body().bytes().expect("request body")).expect("valid json");
    assert_eq!(req_json["SecretId"], "prod/temporal/secret");
    assert_eq!(req_json["VersionId"], "ver-123");
    assert_eq!(req_json["VersionStage"], "AWSCURRENT");

    // Without session token.
    let (http_client_no_tok, capture_no_tok) = make_capture_client(body, 200);
    let input_no_tok = sample_input("us-east-1", None);
    let client_no_tok = build_test_client(&input_no_tok, http_client_no_tok, fast_timeouts(), None);
    let got = fetch_secret(&client_no_tok, &input_no_tok)
        .await
        .expect("capture without session token ok");
    assert_eq!(got.as_slice(), b"value-1");

    let req_no_tok = capture_no_tok.expect_request();
    assert_eq!(
        req_no_tok.uri(),
        "https://secretsmanager.us-east-1.amazonaws.com/"
    );
    assert!(req_no_tok.headers().get("x-amz-security-token").is_none());
    let auth_no_tok = req_no_tok
        .headers()
        .get("authorization")
        .expect("authorization header");
    assert!(auth_no_tok.contains("/us-east-1/secretsmanager/aws4_request"));
    assert!(!auth_no_tok.contains("x-amz-security-token"));
}

#[tokio::test]
async fn capture_stub_ignores_poisoned_aws_environment_variables() {
    let _guard = ENV_MUTEX.lock().expect("env mutex");
    const POISONED_ACCESS_KEY: &str = concat!("AKIA", "POISONEDENV00000");
    let vars = [
        ("AWS_ACCESS_KEY_ID", POISONED_ACCESS_KEY),
        ("AWS_SECRET_ACCESS_KEY", "POISONED_ENV_SECRET_KEY"),
        ("AWS_SESSION_TOKEN", "POISONED_ENV_SESSION_TOKEN"),
        ("AWS_REGION", "ap-south-2"),
        ("AWS_DEFAULT_REGION", "ap-northeast-3"),
        ("AWS_ENDPOINT_URL", "http://127.0.0.1:9"),
        ("AWS_ENDPOINT_URL_SECRETSMANAGER", "http://127.0.0.1:9"),
        ("AWS_PROFILE", "poisoned-profile"),
    ];
    for (k, v) in vars {
        unsafe { std::env::set_var(k, v) };
    }
    let result = {
        let (http_client, capture) = make_capture_client(secret_string_json("clean"), 200);
        let input = sample_input("us-west-2", Some(TEST_SESSION_TOKEN));
        let client = build_test_client(&input, http_client, fast_timeouts(), None);
        let got = fetch_secret(&client, &input).await;
        (got, capture.expect_request())
    };
    for (k, _) in vars {
        unsafe { std::env::remove_var(k) };
    }

    let (got, req) = result;
    assert_eq!(got.expect("ok").as_slice(), b"clean");
    assert_eq!(req.uri(), "https://secretsmanager.us-west-2.amazonaws.com/");
    let auth = req.headers().get("authorization").expect("auth");
    assert!(auth.contains(TEST_ACCESS_KEY));
    assert!(!auth.contains(POISONED_ACCESS_KEY));
    assert!(auth.contains("/us-west-2/secretsmanager/aws4_request"));
    assert_eq!(
        req.headers().get("x-amz-security-token"),
        Some(TEST_SESSION_TOKEN)
    );
}

#[tokio::test]
async fn bounded_retries_cap_at_three_attempts_and_recover_from_transient_500() {
    let attempts = Arc::new(AtomicUsize::new(0));
    let seen_targets = Arc::new(Mutex::new(Vec::new()));
    let http_client = SharedHttpClient::new(HttpsOnlyHttpClient(SharedHttpClient::new(
        SequenceHttpClient {
            responses: Arc::new(Mutex::new(vec![
                (500, r#"{"__type":"InternalServiceError","message":"boom1"}"#.to_owned()),
                (500, r#"{"__type":"InternalServiceError","message":"boom2"}"#.to_owned()),
                (500, r#"{"__type":"InternalServiceError","message":"boom3"}"#.to_owned()),
                (200, secret_string_json("never-reached")),
            ])),
            attempts: attempts.clone(),
            seen_targets: seen_targets.clone(),
        },
    )));
    let input = sample_input("us-east-1", None);
    let client = build_test_client(&input, http_client, fast_timeouts(), None);
    let err = fetch_secret(&client, &input).await.unwrap_err();
    assert_eq!(err, SecretError::RequestFailed);
    assert_eq!(attempts.load(Ordering::SeqCst), 3);

    // Transient failure followed by 200 succeeds on attempt 2.
    let attempts2 = Arc::new(AtomicUsize::new(0));
    let http_client2 = SharedHttpClient::new(HttpsOnlyHttpClient(SharedHttpClient::new(
        SequenceHttpClient {
            responses: Arc::new(Mutex::new(vec![
                (500, r#"{"__type":"InternalServiceError","message":"transient"}"#.to_owned()),
                (200, secret_string_json("recovered")),
            ])),
            attempts: attempts2.clone(),
            seen_targets: Arc::new(Mutex::new(Vec::new())),
        },
    )));
    let client2 = build_test_client(&input, http_client2, fast_timeouts(), None);
    let got = fetch_secret(&client2, &input).await.expect("recovered ok");
    assert_eq!(got.as_slice(), b"recovered");
    assert_eq!(attempts2.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn https_only_guard_rejects_plaintext_http_endpoint() {
    let (http_client, _capture) = make_capture_client(secret_string_json("nope"), 200);
    let input = sample_input("us-east-1", None);
    let client = build_test_client(
        &input,
        http_client,
        fast_timeouts(),
        Some("http://127.0.0.1:12345"),
    );
    let err = fetch_secret(&client, &input).await.unwrap_err();
    assert_eq!(err, SecretError::RequestFailed);
}

#[test]
fn corrupt_trust_chain_returns_redacted_tls_error_without_panic() {
    assert_eq!(
        build_test_http_client(b"not a valid pem").unwrap_err(),
        SecretError::TlsConfig
    );
    assert_eq!(
        build_test_http_client(b"").unwrap_err(),
        SecretError::TlsConfig
    );
    assert_eq!(
        build_test_http_client(
            b"-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
        )
        .unwrap_err(),
        SecretError::TlsConfig
    );
}

#[tokio::test]
async fn loopback_https_trusted_ca_returns_string_and_raw_binary_without_double_decode() {
    let base64_looking_bytes = b"c2VjcmV0LWxvb2tpbmctbGlrZS1iYXNlNjQ=\0\xff\xfe".to_vec();
    let bin_json = secret_binary_json(&base64_looking_bytes);
    let bin_json_clone = bin_json.clone();

    let (endpoint, hits, server) = start_https_server(move |req| {
        let mode = req
            .headers()
            .get("x-amz-target")
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default()
            .to_owned();
        let bin_body = bin_json_clone.clone();
        async move {
            assert_eq!(mode, "secretsmanager.GetSecretValue");
            HyperResponse::builder()
                .status(200)
                .header("content-type", "application/x-amz-json-1.1")
                .body(Full::new(Bytes::from(bin_body)))
                .expect("resp")
        }
    })
    .await;

    let http_client = build_test_http_client(CA_A_PEM).expect("trusted CA client");
    let input = sample_input("us-east-1", Some(TEST_SESSION_TOKEN));
    let client = build_test_client(&input, http_client, fast_timeouts(), Some(&endpoint));
    let got = execute_secret_fetch(client, input, None, fast_timeouts())
        .await
        .expect("trusted loopback HTTPS succeeds");
    assert_eq!(got.as_slice(), base64_looking_bytes.as_slice());
    assert_eq!(hits.load(Ordering::SeqCst), 1);

    // Untrusted CA must fail TLS handshake cleanly.
    let untrusted_client = build_test_http_client(CA_B_PEM).expect("untrusted CA client");
    let input2 = sample_input("us-east-1", None);
    let client2 = build_test_client(&input2, untrusted_client, fast_timeouts(), Some(&endpoint));
    let err = execute_secret_fetch(client2, input2, None, fast_timeouts())
        .await
        .unwrap_err();
    assert_eq!(err, SecretError::RequestFailed);
    assert_eq!(hits.load(Ordering::SeqCst), 1, "untrusted TLS must never reach handler");

    server.abort();
}

#[tokio::test]
async fn loopback_https_rejects_both_and_neither_secret_variants() {
    let both = serde_json::json!({
        "SecretString": "s",
        "SecretBinary": aws_smithy_types::base64::encode(b"b"),
    })
    .to_string();
    let (ep_both, _, srv_both) = start_https_server(move |_| {
        let body = both.clone();
        async move {
            HyperResponse::builder()
                .status(200)
                .header("content-type", "application/x-amz-json-1.1")
                .body(Full::new(Bytes::from(body)))
                .expect("resp")
        }
    })
    .await;

    let http_client = build_test_http_client(CA_A_PEM).expect("client");
    let input = sample_input("us-east-1", None);
    let client = build_test_client(&input, http_client, fast_timeouts(), Some(&ep_both));
    assert_eq!(
        execute_secret_fetch(client, input, None, fast_timeouts())
            .await
            .unwrap_err(),
        SecretError::InvalidResponse
    );
    srv_both.abort();

    let (ep_empty, _, srv_empty) = start_https_server(move |_| async move {
        HyperResponse::builder()
            .status(200)
            .header("content-type", "application/x-amz-json-1.1")
            .body(Full::new(Bytes::from("{}")))
            .expect("resp")
    })
    .await;
    let http_client2 = build_test_http_client(CA_A_PEM).expect("client");
    let input2 = sample_input("us-east-1", None);
    let client2 = build_test_client(&input2, http_client2, fast_timeouts(), Some(&ep_empty));
    assert_eq!(
        execute_secret_fetch(client2, input2, None, fast_timeouts())
            .await
            .unwrap_err(),
        SecretError::InvalidResponse
    );
    srv_empty.abort();
}

#[tokio::test]
async fn loopback_https_handles_timeout_and_cancellation_before_and_during_io() {
    let release = Arc::new(Notify::new());
    let release_srv = release.clone();
    let entered = Arc::new(Notify::new());
    let entered_srv = entered.clone();

    let (endpoint, hits, server) = start_https_server(move |_| {
        let release_req = release_srv.clone();
        let entered_req = entered_srv.clone();
        async move {
            entered_req.notify_one();
            release_req.notified().await;
            HyperResponse::builder()
                .status(200)
                .header("content-type", "application/x-amz-json-1.1")
                .body(Full::new(Bytes::from(secret_string_json("too-late"))))
                .expect("resp")
        }
    })
    .await;

    // 1. Pre-cancelled token never contacts server.
    let pre_cancel = CancellationToken::new();
    pre_cancel.cancel();
    let http_client = build_test_http_client(CA_A_PEM).expect("client");
    let input = sample_input("us-east-1", None);
    let client = build_test_client(&input, http_client, fast_timeouts(), Some(&endpoint));
    assert_eq!(
        execute_secret_fetch(client, input, Some(pre_cancel), fast_timeouts())
            .await
            .unwrap_err(),
        SecretError::Cancelled
    );
    assert_eq!(hits.load(Ordering::SeqCst), 0);

    // 2. Cancellation during in-flight I/O aborts promptly.
    let inflight_cancel = CancellationToken::new();
    let cancel_trigger = inflight_cancel.clone();
    let http_client2 = build_test_http_client(CA_A_PEM).expect("client");
    let input2 = sample_input("us-east-1", None);
    let client2 = build_test_client(&input2, http_client2, fast_timeouts(), Some(&endpoint));
    let entered_wait = entered.clone();
    let canceller = tokio::spawn(async move {
        entered_wait.notified().await;
        cancel_trigger.cancel();
    });
    assert_eq!(
        execute_secret_fetch(client2, input2, Some(inflight_cancel), fast_timeouts())
            .await
            .unwrap_err(),
        SecretError::Cancelled
    );
    canceller.await.expect("canceller joined");

    // 3. Stalled response exceeding operation timeout returns Timeout.
    let short = TransportTimeouts {
        connect_timeout: Duration::from_secs(2),
        attempt_timeout: Duration::from_secs(2),
        operation_timeout: Duration::from_millis(80),
        max_attempts: 1,
        initial_backoff: Some(Duration::from_millis(5)),
    };
    let http_client3 = build_test_http_client(CA_A_PEM).expect("client");
    let input3 = sample_input("us-east-1", None);
    let client3 = build_test_client(&input3, http_client3, short, Some(&endpoint));
    assert_eq!(
        execute_secret_fetch(client3, input3, None, short)
            .await
            .unwrap_err(),
        SecretError::Timeout
    );

    release.notify_waiters();
    server.abort();
}

struct RecordedCallback {
    calls: AtomicUsize,
    last_ok: Mutex<Option<u8>>,
    last_bytes: Mutex<Vec<u8>>,
    accept: bool,
}

unsafe extern "C" fn record_cb(
    user_data: *mut libc::c_void,
    _box_id: u64,
    ok: u8,
    data: *const u8,
    size: libc::size_t,
) -> u8 {
    let state = unsafe { &*(user_data as *const RecordedCallback) };
    state.calls.fetch_add(1, Ordering::SeqCst);
    *state.last_ok.lock().expect("lock") = Some(ok);
    let slice = if size == 0 || data.is_null() {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(data, size) }
    };
    *state.last_bytes.lock().expect("lock") = slice.to_vec();
    if state.accept { 1 } else { 0 }
}

#[test]
fn completion_guard_fires_exactly_once_on_drop_and_late_delivery() {
    let state = RecordedCallback {
        calls: AtomicUsize::new(0),
        last_ok: Mutex::new(None),
        last_bytes: Mutex::new(Vec::new()),
        accept: false,
    };
    {
        let _guard = CompletionGuard::new(
            record_cb,
            (&state as *const RecordedCallback).cast_mut().cast(),
            7,
        );
        // Simulate task panic / future drop without calling finish_*.
    }
    assert_eq!(state.calls.load(Ordering::SeqCst), 1);
    assert_eq!(*state.last_ok.lock().expect("lock"), Some(0));
    assert_eq!(
        state.last_bytes.lock().expect("lock").as_slice(),
        SecretError::TaskPanicked.as_str().as_bytes()
    );

    let ok_state = RecordedCallback {
        calls: AtomicUsize::new(0),
        last_ok: Mutex::new(None),
        last_bytes: Mutex::new(Vec::new()),
        accept: false,
    };
    let guard = CompletionGuard::new(
        record_cb,
        (&ok_state as *const RecordedCallback).cast_mut().cast(),
        9,
    );
    assert!(!guard.finish_ok(Zeroizing::new(b"secret-bytes".to_vec())));
    assert_eq!(ok_state.calls.load(Ordering::SeqCst), 1);
    assert_eq!(*ok_state.last_ok.lock().expect("lock"), Some(1));
    assert_eq!(ok_state.last_bytes.lock().expect("lock").as_slice(), b"secret-bytes");
}

#[test]
fn ffi_entrypoint_rejects_null_nonzero_malformed_and_precancelled() {
    let state = RecordedCallback {
        calls: AtomicUsize::new(0),
        last_ok: Mutex::new(None),
        last_bytes: Mutex::new(Vec::new()),
        accept: true,
    };
    let state_ptr = (&state as *const RecordedCallback).cast_mut().cast();

    unsafe {
        temporal_blood_core_get_secret(
            std::ptr::null_mut(),
            std::ptr::null(),
            8,
            std::ptr::null(),
            1,
            state_ptr,
            Some(record_cb),
        );
    }
    assert_eq!(state.calls.load(Ordering::SeqCst), 1);
    assert_eq!(*state.last_ok.lock().expect("lock"), Some(0));
    assert_eq!(
        state.last_bytes.lock().expect("lock").as_slice(),
        SecretError::MalformedRequest.as_str().as_bytes()
    );

    let state2 = RecordedCallback {
        calls: AtomicUsize::new(0),
        last_ok: Mutex::new(None),
        last_bytes: Mutex::new(Vec::new()),
        accept: false,
    };
    let blob = pack_request([
        "us-east-1",
        TEST_ACCESS_KEY,
        TEST_SECRET_KEY,
        "",
        "prod/secret",
        "",
        "",
    ]);
    let cancel = crate::CancellationToken {
        token: CancellationToken::new(),
    };
    cancel.token.cancel();

    unsafe {
        temporal_blood_core_get_secret(
            std::ptr::null_mut(),
            blob.as_ptr(),
            blob.len(),
            &cancel,
            2,
            (&state2 as *const RecordedCallback).cast_mut().cast(),
            Some(record_cb),
        );
    }
    assert_eq!(state2.calls.load(Ordering::SeqCst), 1);
    assert_eq!(*state2.last_ok.lock().expect("lock"), Some(0));
    assert_eq!(
        state2.last_bytes.lock().expect("lock").as_slice(),
        SecretError::Cancelled.as_str().as_bytes()
    );
}
