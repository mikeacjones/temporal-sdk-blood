//! Custom rustls `ServerCertVerifier` policies for extended Temporal TLS configuration.
//!
//! Supports two mutually exclusive custom verification modes:
//! - **Multi-server-name verification (`verification_server_names`)**: requires a supplied
//!   root CA PEM bundle and succeeds when the server certificate chains to that CA, is valid
//!   at `now`, and matches **any** configured DNS or IP `ServerName`.
//! - **Hostname-only verification opt-out (`disable_host_verification`)**: retains full
//!   WebPKI certificate-chain, validity-period, key-usage, and TLS 1.2/1.3 signature
//!   verification against either the supplied root CA or the host OS native root store,
//!   skipping only the leaf SAN/hostname check.

use crate::connect::TlsVerificationPolicy;
use rustls::{
    CertificateError, DigitallySignedStruct, Error as RustlsError, RootCertStore, SignatureScheme,
    client::{
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
        verify_server_cert_signed_by_trust_anchor, verify_server_name,
    },
    crypto::{
        CryptoProvider, WebPkiSupportedAlgorithms, verify_tls12_signature, verify_tls13_signature,
    },
    pki_types::{CertificateDer, ServerName, UnixTime, pem::PemObject as _},
    server::ParsedCertificate,
};
use std::{io::Cursor, sync::Arc};
use tracing::warn;

#[derive(Debug)]
enum HostCheckMode {
    MultiName(Vec<ServerName<'static>>),
    Disabled,
}

/// Unified rustls `ServerCertVerifier` enforcing full WebPKI chain, validity, and
/// handshake signature verification under either multi-name matching or hostname opt-out.
#[derive(Debug)]
pub(crate) struct PolicyServerCertVerifier {
    roots: Arc<RootCertStore>,
    supported_algs: WebPkiSupportedAlgorithms,
    host_check: HostCheckMode,
}

impl PolicyServerCertVerifier {
    fn multi_name(
        roots: RootCertStore,
        server_names: Vec<ServerName<'static>>,
        supported_algs: WebPkiSupportedAlgorithms,
    ) -> Self {
        Self {
            roots: Arc::new(roots),
            supported_algs,
            host_check: HostCheckMode::MultiName(server_names),
        }
    }

    fn no_host_check(roots: RootCertStore, supported_algs: WebPkiSupportedAlgorithms) -> Self {
        Self {
            roots: Arc::new(roots),
            supported_algs,
            host_check: HostCheckMode::Disabled,
        }
    }
}

impl ServerCertVerifier for PolicyServerCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, RustlsError> {
        let cert = ParsedCertificate::try_from(end_entity)?;

        // Always verify certificate chain to trusted roots, validity window, serverAuth EKU,
        // and chain signatures regardless of hostname policy.
        verify_server_cert_signed_by_trust_anchor(
            &cert,
            &self.roots,
            intermediates,
            now,
            self.supported_algs.all,
        )?;

        match &self.host_check {
            HostCheckMode::Disabled => Ok(ServerCertVerified::assertion()),
            HostCheckMode::MultiName(names) => {
                let mut last_err = None;
                for candidate in names {
                    match verify_server_name(&cert, candidate) {
                        Ok(()) => return Ok(ServerCertVerified::assertion()),
                        Err(err) => last_err = Some(err),
                    }
                }
                Err(last_err.unwrap_or(RustlsError::InvalidCertificate(
                    CertificateError::NotValidForName,
                )))
            }
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        verify_tls12_signature(message, cert, dss, &self.supported_algs)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        verify_tls13_signature(message, cert, dss, &self.supported_algs)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.supported_algs.supported_schemes()
    }
}

fn supported_algorithms() -> WebPkiSupportedAlgorithms {
    let provider = CryptoProvider::get_default()
        .cloned()
        .unwrap_or_else(|| Arc::new(rustls::crypto::aws_lc_rs::default_provider()));
    provider.signature_verification_algorithms
}

fn parse_root_cert_store(ca_pem: &[u8]) -> anyhow::Result<RootCertStore> {
    let certs: Vec<CertificateDer<'static>> =
        CertificateDer::pem_reader_iter(&mut Cursor::new(ca_pem))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|err| anyhow::anyhow!("Failed to parse CA certificate PEM: {err}"))?;

    let mut roots = RootCertStore::empty();
    roots.add_parsable_certificates(certs);
    if roots.is_empty() {
        return Err(anyhow::anyhow!(
            "None of the provided CA certificates could be parsed. \
             Ensure the PEM data contains valid X.509 certificates."
        ));
    }
    Ok(roots)
}

fn load_native_root_cert_store() -> anyhow::Result<RootCertStore> {
    let native_result = rustls_native_certs::load_native_certs();
    if !native_result.errors.is_empty() {
        warn!(
            "errors occurred when loading native TLS root certs: {:?}",
            native_result.errors
        );
    }
    if native_result.certs.is_empty() {
        return Err(anyhow::anyhow!("No native TLS root certificates found"));
    }
    let mut roots = RootCertStore::empty();
    roots.add_parsable_certificates(native_result.certs);
    if roots.is_empty() {
        return Err(anyhow::anyhow!(
            "Native TLS root certificates were found but none could be parsed"
        ));
    }
    Ok(roots)
}

fn parse_server_names(names: &[String]) -> anyhow::Result<Vec<ServerName<'static>>> {
    if names.is_empty() {
        return Err(anyhow::anyhow!(
            "verification_server_names must not be empty when set"
        ));
    }
    let mut parsed = Vec::with_capacity(names.len());
    for raw in names {
        let server_name = ServerName::try_from(raw.as_str())
            .map_err(|err| anyhow::anyhow!("Invalid TLS verification server name {raw:?}: {err}"))?
            .to_owned();
        parsed.push(server_name);
    }
    Ok(parsed)
}

/// Build a custom rustls `ServerCertVerifier` from a validated `TlsVerificationPolicy`
/// and optional PEM-encoded root CA bundle.
pub(crate) fn build_server_cert_verifier(
    policy: &TlsVerificationPolicy,
    server_root_ca_cert: Option<&[u8]>,
) -> anyhow::Result<Arc<dyn ServerCertVerifier>> {
    if policy.verification_server_names.is_some() && policy.disable_host_verification {
        return Err(anyhow::anyhow!(
            "Cannot set both verification_server_names and disable_host_verification"
        ));
    }

    let non_empty_ca = server_root_ca_cert.filter(|bytes| !bytes.is_empty());

    if let Some(names) = &policy.verification_server_names {
        let parsed_names = parse_server_names(names)?;
        let Some(ca_pem) = non_empty_ca else {
            return Err(anyhow::anyhow!(
                "verification_server_names requires server_root_ca_cert to be provided"
            ));
        };
        let roots = parse_root_cert_store(ca_pem)?;
        return Ok(Arc::new(PolicyServerCertVerifier::multi_name(
            roots,
            parsed_names,
            supported_algorithms(),
        )));
    }

    if policy.disable_host_verification {
        let roots = match non_empty_ca {
            Some(ca_pem) => parse_root_cert_store(ca_pem)?,
            None => load_native_root_cert_store()?,
        };
        return Ok(Arc::new(PolicyServerCertVerifier::no_host_check(
            roots,
            supported_algorithms(),
        )));
    }

    Err(anyhow::anyhow!(
        "No custom TLS verification policy requested"
    ))
}

#[cfg(test)]
#[path = "tls_policy_tests.rs"]
mod tests;
