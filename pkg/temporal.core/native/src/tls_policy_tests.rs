use super::*;
use rustls::{
    ClientConfig, ClientConnection, ServerConfig, ServerConnection,
    pki_types::PrivateKeyDer,
    time_provider::TimeProvider,
};
use std::time::Duration;

// Deterministic ECDSA P-256 (ecdsa-with-SHA256) X.509 v3 test fixtures.
// Validity window:
//   notBefore = 2027-01-01T12:07:28Z (1798805248)
//   notAfter  = 2036-12-29T12:07:28Z (2114165248)
const VALID_TIME: UnixTime = UnixTime::since_unix_epoch(Duration::from_secs(1_830_297_600)); // 2028-01-01T00:00:00Z
const EXPIRED_TIME: UnixTime = UnixTime::since_unix_epoch(Duration::from_secs(2_114_380_800)); // 2037-01-01T00:00:00Z
const NOT_YET_VALID_TIME: UnixTime = UnixTime::since_unix_epoch(Duration::from_secs(1_767_225_600)); // 2026-01-01T00:00:00Z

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

// Intermediate CA signed by CA_A_PEM.
const INTERMEDIATE_CA_PEM: &[u8] = b"\
-----BEGIN CERTIFICATE-----
MIIBVzCB/aADAgECAgkAkicyU+SxdiYwCgYIKoZIzj0EAwIwGTEXMBUGA1UEAwwO
VGVzdCBSb290IENBIEEwHhcNMjcwMTAxMTIwNzI4WhcNMzcxMjE0MTIwNzI4WjAh
MR8wHQYDVQQDDBZUZXN0IEludGVybWVkaWF0ZSBDQSBBMFkwEwYHKoZIzj0CAQYI
KoZIzj0DAQcDQgAEOW4uLK/Pg3rHxDEq7U+zze88Xlig1DZlCtrP0YL8mrLVcLz8
jBtEFv7Sk1LTpPHxmCvbREkr3OBVCa6o8ffM4qMmMCQwEgYDVR0TAQH/BAgwBgEB
/wIBADAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZIzj0EAwIDSQAwRgIhAM4BV0wfHM31
D56TMRkS8jtSSf38epgTnc67uK2jk1TdAiEA8wDGzCgXdvx+IFYccKV7XHjff8M1
c2rfDYFni0L8g/Y=
-----END CERTIFICATE-----
";

// Leaf signed by INTERMEDIATE_CA_PEM with SAN DNS:chained.example.com.
const LEAF_CHAINED_PEM: &[u8] = b"\
-----BEGIN CERTIFICATE-----
MIIBizCCATGgAwIBAgIJAJCb0acKXf+RMAoGCCqGSM49BAMCMCExHzAdBgNVBAMM
FlRlc3QgSW50ZXJtZWRpYXRlIENBIEEwHhcNMjcwMTAxMTIwNzI4WhcNMzYxMjI5
MTIwNzI4WjAeMRwwGgYDVQQDDBNjaGFpbmVkLmV4YW1wbGUuY29tMFkwEwYHKoZI
zj0CAQYIKoZIzj0DAQcDQgAEio5HXfYLjvP65RW+aOmVBRvk5imJKP0iK/PNWH7O
fA+FzxUPIz2xzW1bqvjHOteXjhpaqiLiEzIC39hb7St47KNVMFMwDAYDVR0TAQH/
BAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwHgYDVR0R
BBcwFYITY2hhaW5lZC5leGFtcGxlLmNvbTAKBggqhkjOPQQDAgNIADBFAiEAwG1y
qxMscz0/Yc2m4yvM1BXn/qyTwmTpDdCLKngre00CIDADAQ/z7kIeidgvq5ypXiSE
W/VH7d+eWZ0dwsWSCVOU
-----END CERTIFICATE-----
";

fn pem_to_cert(pem: &[u8]) -> CertificateDer<'static> {
    CertificateDer::from_pem_slice(pem).expect("valid test certificate PEM")
}

fn server_name(s: &str) -> ServerName<'static> {
    ServerName::try_from(s).expect("valid server name").to_owned()
}

fn multi_name_policy(names: &[&str]) -> TlsVerificationPolicy {
    TlsVerificationPolicy {
        verification_server_names: Some(names.iter().map(|s| (*s).to_owned()).collect()),
        disable_host_verification: false,
    }
}

fn no_host_check_policy() -> TlsVerificationPolicy {
    TlsVerificationPolicy {
        verification_server_names: None,
        disable_host_verification: true,
    }
}

#[test]
fn multi_name_matches_first_name() {
    let verifier = build_server_cert_verifier(
        &multi_name_policy(&["primary.example.com", "unrelated.example.com"]),
        Some(CA_A_PEM),
    )
    .unwrap();

    // SNI passed to verify_server_cert is intentionally different from the cert SANs
    // to prove the verifier checks the configured verification_server_names list.
    verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("sni.ignored.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap();
}

#[test]
fn multi_name_matches_second_name() {
    let verifier = build_server_cert_verifier(
        &multi_name_policy(&["mismatch.example.com", "secondary.example.com"]),
        Some(CA_A_PEM),
    )
    .unwrap();

    verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("sni.ignored.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap();
}

#[test]
fn multi_name_matches_wildcard_san() {
    let verifier = build_server_cert_verifier(
        &multi_name_policy(&["mismatch.example.com", "api.wild.example.com"]),
        Some(CA_A_PEM),
    )
    .unwrap();

    verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("sni.ignored.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap();
}

#[test]
fn multi_name_matches_ipv4_and_ipv6_san() {
    let v4_verifier =
        build_server_cert_verifier(&multi_name_policy(&["127.0.0.1"]), Some(CA_A_PEM)).unwrap();
    v4_verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("sni.ignored.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap();

    let v6_verifier =
        build_server_cert_verifier(&multi_name_policy(&["::1"]), Some(CA_A_PEM)).unwrap();
    v6_verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("sni.ignored.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap();
}

#[test]
fn multi_name_verifies_intermediate_chain() {
    let verifier = build_server_cert_verifier(
        &multi_name_policy(&["chained.example.com"]),
        Some(CA_A_PEM),
    )
    .unwrap();

    verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_CHAINED_PEM),
            &[pem_to_cert(INTERMEDIATE_CA_PEM)],
            &server_name("sni.ignored.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap();

    // Without the intermediate certificate, chain validation must fail.
    let err = verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_CHAINED_PEM),
            &[],
            &server_name("sni.ignored.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        err,
        RustlsError::InvalidCertificate(CertificateError::UnknownIssuer)
    ));
}

#[test]
fn multi_name_rejects_when_all_names_mismatch() {
    let verifier = build_server_cert_verifier(
        &multi_name_policy(&["nope1.example.com", "nope2.example.com", "10.0.0.1"]),
        Some(CA_A_PEM),
    )
    .unwrap();

    let err = verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("primary.example.com"),
            &[],
            VALID_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        err,
        RustlsError::InvalidCertificate(
            CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. }
        )
    ));
}

#[test]
fn multi_name_rejects_wrong_ca() {
    let verifier = build_server_cert_verifier(
        &multi_name_policy(&["primary.example.com"]),
        Some(CA_B_PEM),
    )
    .unwrap();

    let err = verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("primary.example.com"),
            &[],
            VALID_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        err,
        RustlsError::InvalidCertificate(CertificateError::UnknownIssuer)
    ));
}

#[test]
fn multi_name_rejects_expired_and_not_yet_valid_certificate() {
    let verifier = build_server_cert_verifier(
        &multi_name_policy(&["primary.example.com"]),
        Some(CA_A_PEM),
    )
    .unwrap();

    let expired_err = verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("primary.example.com"),
            &[],
            EXPIRED_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        expired_err,
        RustlsError::InvalidCertificate(
            CertificateError::Expired | CertificateError::ExpiredContext { .. }
        )
    ));

    let early_err = verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("primary.example.com"),
            &[],
            NOT_YET_VALID_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        early_err,
        RustlsError::InvalidCertificate(
            CertificateError::NotValidYet | CertificateError::NotValidYetContext { .. }
        )
    ));
}

#[test]
fn build_rejects_invalid_server_names_empty_list_missing_ca_invalid_ca_and_conflicts() {
    // Conflicting modes
    let conflict = TlsVerificationPolicy {
        verification_server_names: Some(vec!["primary.example.com".to_owned()]),
        disable_host_verification: true,
    };
    let err = build_server_cert_verifier(&conflict, Some(CA_A_PEM)).unwrap_err();
    assert!(err.to_string().contains("Cannot set both"));

    // Empty list
    let err = build_server_cert_verifier(&multi_name_policy(&[]), Some(CA_A_PEM)).unwrap_err();
    assert!(err.to_string().contains("must not be empty"));

    // Invalid DNS / IP server names
    for bad in ["", " ", "not a host", "*.wild.example.com", "https://example.com"] {
        let err = build_server_cert_verifier(&multi_name_policy(&[bad]), Some(CA_A_PEM))
            .unwrap_err();
        assert!(
            err.to_string().contains("Invalid TLS verification server name"),
            "unexpected error for {bad:?}: {err}"
        );
    }

    // Missing CA (None and empty slice)
    let err =
        build_server_cert_verifier(&multi_name_policy(&["primary.example.com"]), None).unwrap_err();
    assert!(err.to_string().contains("requires server_root_ca_cert"));

    let err = build_server_cert_verifier(&multi_name_policy(&["primary.example.com"]), Some(b""))
        .unwrap_err();
    assert!(err.to_string().contains("requires server_root_ca_cert"));

    // Invalid / unparsable CA PEM
    let err = build_server_cert_verifier(
        &multi_name_policy(&["primary.example.com"]),
        Some(b"not a valid pem"),
    )
    .unwrap_err();
    assert!(err.to_string().contains("CA certificate"));
}

#[test]
fn disable_host_verification_accepts_mismatched_hostname_with_valid_ca() {
    let verifier =
        build_server_cert_verifier(&no_host_check_policy(), Some(CA_A_PEM)).unwrap();

    verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("completely-different-host.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap();
}

#[test]
fn disable_host_verification_still_rejects_wrong_ca_and_expired_certificate() {
    // Wrong CA must still fail even when host verification is disabled.
    let wrong_ca_verifier =
        build_server_cert_verifier(&no_host_check_policy(), Some(CA_B_PEM)).unwrap();
    let err = wrong_ca_verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("completely-different-host.invalid"),
            &[],
            VALID_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        err,
        RustlsError::InvalidCertificate(CertificateError::UnknownIssuer)
    ));

    // Expired cert must still fail even when host verification is disabled.
    let valid_ca_verifier =
        build_server_cert_verifier(&no_host_check_policy(), Some(CA_A_PEM)).unwrap();
    let expired_err = valid_ca_verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("completely-different-host.invalid"),
            &[],
            EXPIRED_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        expired_err,
        RustlsError::InvalidCertificate(
            CertificateError::Expired | CertificateError::ExpiredContext { .. }
        )
    ));
}

#[test]
fn disable_host_verification_without_custom_ca_uses_native_roots_and_rejects_untrusted_cert() {
    let verifier = build_server_cert_verifier(&no_host_check_policy(), None).unwrap();

    // LEAF_MULTI_SAN_PEM is signed by our test CA_A, which is NOT in the OS root store.
    let err = verifier
        .verify_server_cert(
            &pem_to_cert(LEAF_MULTI_SAN_PEM),
            &[],
            &server_name("primary.example.com"),
            &[],
            VALID_TIME,
        )
        .unwrap_err();
    assert!(matches!(
        err,
        RustlsError::InvalidCertificate(CertificateError::UnknownIssuer)
    ));
}

#[derive(Debug)]
struct FixedTimeProvider(UnixTime);

impl TimeProvider for FixedTimeProvider {
    fn current_time(&self) -> Option<UnixTime> {
        Some(self.0)
    }
}

fn run_in_memory_tls_handshake(
    verifier: Arc<dyn ServerCertVerifier>,
    sni: &str,
    now: UnixTime,
) -> Result<(), RustlsError> {
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let server_key = PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(LEAF_MULTI_SAN_KEY_PKCS8_DER));
    let server_cfg = Arc::new(
        ServerConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![pem_to_cert(LEAF_MULTI_SAN_PEM)], server_key)
            .unwrap(),
    );
    let client_cfg = Arc::new(
        ClientConfig::builder_with_details(provider, Arc::new(FixedTimeProvider(now)))
            .with_safe_default_protocol_versions()
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_no_client_auth(),
    );

    let mut client = ClientConnection::new(client_cfg, server_name(sni)).unwrap();
    let mut server = ServerConnection::new(server_cfg).unwrap();

    let mut c_to_s = Vec::new();
    let mut s_to_c = Vec::new();

    for _ in 0..16 {
        c_to_s.clear();
        while client.wants_write() {
            client.write_tls(&mut c_to_s).unwrap();
        }
        if !c_to_s.is_empty() {
            let mut slice = c_to_s.as_slice();
            server.read_tls(&mut slice).unwrap();
            server.process_new_packets()?;
        }

        s_to_c.clear();
        while server.wants_write() {
            server.write_tls(&mut s_to_c).unwrap();
        }
        if !s_to_c.is_empty() {
            let mut slice = s_to_c.as_slice();
            client.read_tls(&mut slice).unwrap();
            client.process_new_packets()?;
        }

        if !client.is_handshaking() && !server.is_handshaking() {
            return Ok(());
        }
    }
    panic!("in-memory TLS handshake did not complete");
}

#[test]
fn full_in_memory_tls_handshake_exercises_cert_and_signature_verification() {
    let multi_verifier = build_server_cert_verifier(
        &multi_name_policy(&["mismatch.example.com", "secondary.example.com"]),
        Some(CA_A_PEM),
    )
    .unwrap();
    assert!(!multi_verifier.supported_verify_schemes().is_empty());

    // Succeeds with mismatched SNI because secondary.example.com matches leaf SAN,
    // proving cert chain, multi-name match, and TLS handshake signature verification all pass.
    run_in_memory_tls_handshake(multi_verifier, "sni-preserved.example.org", VALID_TIME).unwrap();

    // DisableHostVerification also completes full TLS handshake with valid CA & mismatched SNI.
    let no_host_verifier =
        build_server_cert_verifier(&no_host_check_policy(), Some(CA_A_PEM)).unwrap();
    run_in_memory_tls_handshake(no_host_verifier, "sni-preserved.example.org", VALID_TIME).unwrap();

    // Wrong CA fails the real TLS handshake even with DisableHostVerification.
    let wrong_ca_verifier =
        build_server_cert_verifier(&no_host_check_policy(), Some(CA_B_PEM)).unwrap();
    let err =
        run_in_memory_tls_handshake(wrong_ca_verifier, "primary.example.com", VALID_TIME)
            .unwrap_err();
    assert!(matches!(
        err,
        RustlsError::InvalidCertificate(CertificateError::UnknownIssuer)
    ));
}
