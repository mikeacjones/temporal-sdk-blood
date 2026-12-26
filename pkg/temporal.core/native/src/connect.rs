//! Private same-crate connect extension for extended TLS certificate verification policies.
//!
//! Exposes `temporal_blood_core_client_connect_ex`, which accepts the standard upstream
//! `ConnectionOptions` alongside an optional `TlsVerificationPolicyOptions` struct. When
//! no custom TLS policy is requested, it delegates directly to upstream
//! `temporal_core_client_connect`. When a custom policy is requested, it installs a
//! custom `rustls::client::danger::ServerCertVerifier` on `temporalio_client::TlsOptions`
//! while preserving SNI, `:authority`, mTLS client identity, runtime ownership, and
//! callback/freeing semantics identically to upstream.

use crate::{
    UserDataHandle, catch_panic,
    client::{
        ClientConnectCallback, Connection, ConnectionOptions, temporal_core_client_connect,
    },
    runtime::Runtime,
    tls_policy::build_server_cert_verifier,
};
use rustls::client::danger::ServerCertVerifier;
use std::sync::Arc;

/// Non-owning byte slice matching `TemporalBloodByteSlice` in `temporal_blood_bridge.h`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct BloodByteSlice {
    pub data: *const u8,
    pub size: libc::size_t,
}

impl BloodByteSlice {
    fn to_str<'a>(self) -> anyhow::Result<&'a str> {
        if self.size == 0 {
            return Ok("");
        }
        if self.data.is_null() {
            return Err(anyhow::anyhow!(
                "null pointer with non-zero length in TLS verification policy"
            ));
        }
        let bytes = unsafe { std::slice::from_raw_parts(self.data, self.size) };
        std::str::from_utf8(bytes)
            .map_err(|err| anyhow::anyhow!("invalid UTF-8 in TLS verification server name: {err}"))
    }
}

/// C ABI struct matching `TemporalBloodTlsVerificationPolicy` in `temporal_blood_bridge.h`.
#[repr(C)]
pub struct TlsVerificationPolicyOptions {
    pub verification_server_names: *const BloodByteSlice,
    pub verification_server_names_len: libc::size_t,
    pub verification_server_names_set: u8,
    pub disable_host_verification: u8,
    pub pad0: u8,
    pub pad1: u8,
    pub pad2: u8,
    pub pad3: u8,
    pub pad4: u8,
    pub pad5: u8,
}

/// Parsed, owned TLS certificate verification policy passed to the verifier builder.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct TlsVerificationPolicy {
    pub verification_server_names: Option<Vec<String>>,
    pub disable_host_verification: bool,
}

impl TlsVerificationPolicy {
    pub(crate) fn is_custom(&self) -> bool {
        self.verification_server_names.is_some() || self.disable_host_verification
    }
}

fn parse_tls_policy(
    raw: *const TlsVerificationPolicyOptions,
) -> anyhow::Result<TlsVerificationPolicy> {
    let Some(raw) = (unsafe { raw.as_ref() }) else {
        return Ok(TlsVerificationPolicy::default());
    };

    let verification_server_names = if raw.verification_server_names_set != 0 {
        let mut names = Vec::with_capacity(raw.verification_server_names_len);
        if raw.verification_server_names_len > 0 {
            if raw.verification_server_names.is_null() {
                return Err(anyhow::anyhow!(
                    "null verification_server_names pointer with non-zero length"
                ));
            }
            let slices = unsafe {
                std::slice::from_raw_parts(
                    raw.verification_server_names,
                    raw.verification_server_names_len,
                )
            };
            for slice in slices {
                names.push(slice.to_str()?.to_owned());
            }
        }
        Some(names)
    } else {
        None
    };

    Ok(TlsVerificationPolicy {
        verification_server_names,
        disable_host_verification: raw.disable_host_verification != 0,
    })
}

fn apply_tls_policy_with<F>(
    connection_options: &mut temporalio_client::ConnectionOptions,
    policy: &TlsVerificationPolicy,
    verifier_builder: F,
) -> anyhow::Result<()>
where
    F: FnOnce(&TlsVerificationPolicy, Option<&[u8]>) -> anyhow::Result<Arc<dyn ServerCertVerifier>>,
{
    if !policy.is_custom() {
        return Ok(());
    }
    let Some(tls_cfg) = connection_options.tls_options.as_mut() else {
        return Err(anyhow::anyhow!(
            "TLS verification policy requires TLS to be enabled"
        ));
    };

    // The pinned temporalio-client rejects simultaneous `server_root_ca_cert` and
    // `server_cert_verifier`. Hand the CA bytes to the verifier so it owns its trust
    // roots, then clear `server_root_ca_cert` while keeping `domain` (SNI / :authority)
    // and `client_tls_options` (mTLS) intact.
    let verifier = verifier_builder(policy, tls_cfg.server_root_ca_cert.as_deref())?;
    tls_cfg.server_root_ca_cert = None;
    tls_cfg.server_cert_verifier = Some(verifier);
    Ok(())
}

/// Private Rust same-crate connect extension exported by
/// `libtemporalio_sdk_core_c_bridge.a`.
///
/// Runtime must live as long as client. Options, `tls_policy`, and user data must live
/// through the callback. Ownership and freeing semantics for `Connection` and error
/// `ByteArray` match `temporal_core_client_connect` exactly.
#[unsafe(no_mangle)]
pub extern "C" fn temporal_blood_core_client_connect_ex(
    runtime: *mut Runtime,
    options: *const ConnectionOptions,
    tls_policy: *const TlsVerificationPolicyOptions,
    user_data: *mut libc::c_void,
    callback: ClientConnectCallback,
) {
    let policy = match parse_tls_policy(tls_policy) {
        Ok(policy) => policy,
        Err(err) => {
            if !runtime.is_null() {
                let runtime = unsafe { &mut *runtime };
                unsafe {
                    callback(
                        user_data,
                        std::ptr::null_mut(),
                        runtime
                            .alloc_utf8(&format!("Invalid TLS policy: {err}"))
                            .into_raw(),
                    );
                }
            }
            return;
        }
    };

    if !policy.is_custom() {
        temporal_core_client_connect(runtime, options, user_data, callback);
        return;
    }

    if runtime.is_null() {
        return;
    }
    let runtime = unsafe { &mut *runtime };

    let Some(options) = (unsafe { options.as_ref() }) else {
        unsafe {
            callback(
                user_data,
                std::ptr::null_mut(),
                runtime
                    .alloc_utf8("Invalid options: null connection options")
                    .into_raw(),
            );
        }
        return;
    };

    // Match upstream semantics: when a gRPC override callback is set, transport-level
    // TLS options are ignored and all calls go through the callback.
    if options.grpc_override_callback.is_some() {
        temporal_core_client_connect(runtime, options, user_data, callback);
        return;
    }

    let mut connection_options: temporalio_client::ConnectionOptions = match options.try_into() {
        Ok(v) => v,
        Err(err) => {
            unsafe {
                callback(
                    user_data,
                    std::ptr::null_mut(),
                    runtime
                        .alloc_utf8(&format!("Invalid options: {err}"))
                        .into_raw(),
                );
            }
            return;
        }
    };

    if let Err(err) = apply_tls_policy_with(
        &mut connection_options,
        &policy,
        build_server_cert_verifier,
    ) {
        unsafe {
            callback(
                user_data,
                std::ptr::null_mut(),
                runtime
                    .alloc_utf8(&format!("Invalid TLS options: {err}"))
                    .into_raw(),
            );
        }
        return;
    }

    let user_data = UserDataHandle(user_data);
    connection_options.metrics_meter = runtime.core.telemetry().get_temporal_metric_meter();
    let runtime_clone = runtime.clone();
    runtime.core.tokio_handle().spawn(async move {
        let mut runtime = runtime_clone;
        let (owned_client, fail) = catch_panic("Connection", async {
            match temporalio_client::Connection::connect(connection_options).await {
                Ok(connection) => {
                    let owned_client = Box::into_raw(Box::new(Connection {
                        runtime: runtime.clone(),
                        core: connection,
                    }));
                    (owned_client, std::ptr::null())
                }
                Err(err) => (
                    std::ptr::null_mut(),
                    runtime
                        .alloc_utf8(&format!("Connection failed: {err}"))
                        .into_raw()
                        .cast_const(),
                ),
            }
        })
        .await
        .unwrap_or_else(|fail| (std::ptr::null_mut(), fail));
        unsafe {
            callback(user_data.into(), owned_client, fail);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustls::{
        DigitallySignedStruct, Error as RustlsError, SignatureScheme,
        client::danger::{HandshakeSignatureValid, ServerCertVerified},
        pki_types::{CertificateDer, ServerName, UnixTime},
    };
    use url::Url;

    #[derive(Debug)]
    struct MockVerifier;

    impl ServerCertVerifier for MockVerifier {
        fn verify_server_cert(
            &self,
            _end_entity: &CertificateDer<'_>,
            _intermediates: &[CertificateDer<'_>],
            _server_name: &ServerName<'_>,
            _ocsp_response: &[u8],
            _now: UnixTime,
        ) -> Result<ServerCertVerified, RustlsError> {
            Ok(ServerCertVerified::assertion())
        }

        fn verify_tls12_signature(
            &self,
            _message: &[u8],
            _cert: &CertificateDer<'_>,
            _dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, RustlsError> {
            Ok(HandshakeSignatureValid::assertion())
        }

        fn verify_tls13_signature(
            &self,
            _message: &[u8],
            _cert: &CertificateDer<'_>,
            _dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, RustlsError> {
            Ok(HandshakeSignatureValid::assertion())
        }

        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            vec![SignatureScheme::RSA_PKCS1_SHA256]
        }
    }

    fn zeroed_policy() -> TlsVerificationPolicyOptions {
        TlsVerificationPolicyOptions {
            verification_server_names: std::ptr::null(),
            verification_server_names_len: 0,
            verification_server_names_set: 0,
            disable_host_verification: 0,
            pad0: 0,
            pad1: 0,
            pad2: 0,
            pad3: 0,
            pad4: 0,
            pad5: 0,
        }
    }

    #[test]
    fn parse_null_policy_returns_default() {
        let policy = parse_tls_policy(std::ptr::null()).unwrap();
        assert!(!policy.is_custom());
        assert_eq!(policy, TlsVerificationPolicy::default());
    }

    #[test]
    fn parse_zeroed_policy_returns_default() {
        let raw = zeroed_policy();
        let policy = parse_tls_policy(&raw).unwrap();
        assert!(!policy.is_custom());
    }

    #[test]
    fn parse_verification_server_names_extracts_utf8_list() {
        let a = "primary.example.com";
        let b = "secondary.example.com";
        let slices = [
            BloodByteSlice {
                data: a.as_ptr(),
                size: a.len(),
            },
            BloodByteSlice {
                data: b.as_ptr(),
                size: b.len(),
            },
        ];
        let raw = TlsVerificationPolicyOptions {
            verification_server_names: slices.as_ptr(),
            verification_server_names_len: slices.len(),
            verification_server_names_set: 1,
            ..zeroed_policy()
        };
        let policy = parse_tls_policy(&raw).unwrap();
        assert!(policy.is_custom());
        assert_eq!(
            policy.verification_server_names,
            Some(vec![a.to_owned(), b.to_owned()])
        );
        assert!(!policy.disable_host_verification);
    }

    #[test]
    fn parse_rejects_null_names_pointer_with_nonzero_len() {
        let raw = TlsVerificationPolicyOptions {
            verification_server_names: std::ptr::null(),
            verification_server_names_len: 1,
            verification_server_names_set: 1,
            ..zeroed_policy()
        };
        let err = parse_tls_policy(&raw).unwrap_err();
        assert!(err.to_string().contains("null verification_server_names"));
    }

    #[test]
    fn parse_rejects_invalid_utf8_name() {
        let bad: [u8; 2] = [0xff, 0xfe];
        let slices = [BloodByteSlice {
            data: bad.as_ptr(),
            size: bad.len(),
        }];
        let raw = TlsVerificationPolicyOptions {
            verification_server_names: slices.as_ptr(),
            verification_server_names_len: slices.len(),
            verification_server_names_set: 1,
            ..zeroed_policy()
        };
        let err = parse_tls_policy(&raw).unwrap_err();
        assert!(err.to_string().contains("invalid UTF-8"));
    }

    #[test]
    fn apply_rejects_custom_policy_without_tls_enabled() {
        let mut conn_opts =
            temporalio_client::ConnectionOptions::new(Url::parse("http://localhost:7233").unwrap())
                .build();
        let policy = TlsVerificationPolicy {
            verification_server_names: None,
            disable_host_verification: true,
        };
        let err = apply_tls_policy_with(&mut conn_opts, &policy, |_, _| Ok(Arc::new(MockVerifier)))
            .unwrap_err();
        assert!(err.to_string().contains("requires TLS"));
    }

    #[test]
    fn apply_installs_verifier_clears_root_ca_and_preserves_domain_and_mtls() {
        let ca_pem = b"-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----\n".to_vec();
        let client_cert = b"client-cert".to_vec();
        let client_key = b"client-key".to_vec();

        let tls = temporalio_client::TlsOptions::builder()
            .server_root_ca_cert(ca_pem.clone())
            .domain("sni.example.com".to_owned())
            .client_tls_options(
                temporalio_client::ClientTlsOptions::builder()
                    .client_cert(client_cert.clone())
                    .client_private_key(client_key.clone())
                    .build(),
            )
            .build();
        let mut conn_opts =
            temporalio_client::ConnectionOptions::new(Url::parse("https://localhost:7233").unwrap())
                .tls_options(tls)
                .build();

        let policy = TlsVerificationPolicy {
            verification_server_names: Some(vec!["alt.example.com".to_owned()]),
            disable_host_verification: false,
        };

        let mut seen_ca: Option<Vec<u8>> = None;
        apply_tls_policy_with(&mut conn_opts, &policy, |_, ca| {
            seen_ca = ca.map(|b| b.to_vec());
            Ok(Arc::new(MockVerifier))
        })
        .unwrap();

        assert_eq!(seen_ca, Some(ca_pem));
        let tls_after = conn_opts.tls_options.as_ref().unwrap();
        assert!(tls_after.server_root_ca_cert.is_none());
        assert!(tls_after.server_cert_verifier.is_some());
        assert_eq!(tls_after.domain.as_deref(), Some("sni.example.com"));
        let mtls = tls_after.client_tls_options.as_ref().unwrap();
        assert_eq!(mtls.client_cert, client_cert);
        assert_eq!(mtls.client_private_key, client_key);
    }

    #[test]
    fn verifier_builder_rejects_conflicting_modes_and_empty_list() {
        let conflict = TlsVerificationPolicy {
            verification_server_names: Some(vec!["a.example.com".to_owned()]),
            disable_host_verification: true,
        };
        let err = build_server_cert_verifier(&conflict, None).unwrap_err();
        assert!(err.to_string().contains("Cannot set both"));

        let empty = TlsVerificationPolicy {
            verification_server_names: Some(Vec::new()),
            disable_host_verification: false,
        };
        let err = build_server_cert_verifier(&empty, None).unwrap_err();
        assert!(err.to_string().contains("must not be empty"));
    }

    #[test]
    fn apply_with_real_verifier_builder_preserves_domain_and_mtls() {
        let client_cert = b"client-cert".to_vec();
        let client_key = b"client-key".to_vec();

        let tls = temporalio_client::TlsOptions::builder()
            .domain("sni.example.com".to_owned())
            .client_tls_options(
                temporalio_client::ClientTlsOptions::builder()
                    .client_cert(client_cert.clone())
                    .client_private_key(client_key.clone())
                    .build(),
            )
            .build();
        let mut conn_opts =
            temporalio_client::ConnectionOptions::new(Url::parse("https://localhost:7233").unwrap())
                .tls_options(tls)
                .build();

        let policy = TlsVerificationPolicy {
            verification_server_names: None,
            disable_host_verification: true,
        };

        apply_tls_policy_with(&mut conn_opts, &policy, build_server_cert_verifier).unwrap();

        let tls_after = conn_opts.tls_options.as_ref().unwrap();
        assert!(tls_after.server_root_ca_cert.is_none());
        assert!(tls_after.server_cert_verifier.is_some());
        assert_eq!(tls_after.domain.as_deref(), Some("sni.example.com"));
        let mtls = tls_after.client_tls_options.as_ref().unwrap();
        assert_eq!(mtls.client_cert, client_cert);
        assert_eq!(mtls.client_private_key, client_key);
    }
}
