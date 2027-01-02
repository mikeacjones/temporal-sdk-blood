# Direct AWS Secrets Manager Profile Resolution

`temporal.env` connects Temporal client environment profiles
(`[profile.<name>.ext.aws_secrets_manager]` and
`TEMPORAL_EXT_AWS_SECRETS_MANAGER_*`) to the in-process SigV4-signed HTTPS
transport in `temporal.core` (`temporal_blood_core_get_secret`).

## Architecture & Package Isolation

```mermaid
flowchart LR
    Profile["Env Config Profile"] --> Direct["AwsSecretsManagerDirect"]
    Direct --> Signed["AwsSignedTransport"]
    Signed --> Creds["AwsCredentialsProvider / AwsEnvironment"]
    Signed --> Core["temporal.Core.get_secret"]
    Core --> Native["CoreLive -> temporal_blood_core_get_secret"]
    Native --> AWS["AWS Secrets Manager (HTTPS + SigV4)"]
```

- `pkg/temporal` remains pure Blood (`caps: []`, zero FFI) and defines
  `AwsCredentials`, `AwsCredentialsProvider`, `SecretsTransport`, and defaulted
  `Core.get_secret`.
- `pkg/temporal.env` remains decoupled from `pkg/temporal.core`
  (`deps: [Dep { name: "temporal" }]`).
- `pkg/temporal.core` owns the native C bridge and packs the 7-field
  little-endian UTF-8 buffer parsed by `native/src/secrets.rs::parse_request`.

## Production Wiring

```blood
provide {
    std.sys.SystemEnv,
    std.sys.SystemFs,
    temporal.core.Runtime,
    temporal.env.System,
    temporal.env.AwsEnvironment,
    temporal.env.AwsSignedTransport,
    temporal.env.AwsSecretsManagerDirect,
} {
    let client = temporal.Client.connect_from_env()?
    defer temporal.Client.close(move client)?
    let info = client.get_system_info()?
}
```

Both eager (`Client.connect_from_env`) and lazy (`Client.init_from_env`)
constructors resolve all referenced secrets before initiating the Temporal gRPC
connection.

## Credential Sources & Refresh Semantics

`temporal.env.AwsEnvironment` implements `temporal.AwsCredentialsProvider` over
`std.sys.Env`:

| Environment variable | Required | Purpose |
|---|---|---|
| `AWS_ACCESS_KEY_ID` | Yes | AWS access key ID (no whitespace/control chars) |
| `AWS_SECRET_ACCESS_KEY` | Yes | AWS secret access key (no whitespace/control chars) |
| `AWS_SESSION_TOKEN` | No | Optional STS session token (empty treated as absent) |
| `AWS_REGION` | No | Optional fallback region (blank skipped) |
| `AWS_DEFAULT_REGION` | No | Secondary fallback region (blank skipped) |

`AwsEnvironment` never fails when both `AWS_REGION` and `AWS_DEFAULT_REGION` are
unset, allowing profile-level `ext.aws_secrets_manager.region` to supply the
region.

`AwsSignedTransport` calls `AwsCredentialsProvider.credentials()` on **every**
`get_secret` invocation without caching. To support IAM role or STS token
rotation, provide a custom `temporal.AwsCredentialsProvider` layer that returns
refreshed `AwsCredentials`.

## Region Precedence

Region is resolved in strict order before calling `temporal.Core.get_secret`:

1. `request.aws_region` (from `ext.aws_secrets_manager.region` or
   `TEMPORAL_EXT_AWS_SECRETS_MANAGER_REGION`)
2. `credentials.aws_region` (`AWS_REGION`, then `AWS_DEFAULT_REGION`)
3. `EnvConfigError.InvalidConfig` (fails before Core is invoked)

## Security & Error Redaction

- `AwsCredentials` intentionally omits `Show` and serialization derives.
- `Core.Memory` records only `RecordedSecretCall` (`request`, `access_key_id`,
  `has_session_token`, `credentials_region`) — never `secret_access_key` or
  `session_token`.
- `AwsSignedTransport` maps provider failures to a fixed
  `EnvConfigError.InvalidConfig` message and `CoreError` failures to fixed
  `EnvConfigError.IoError` messages (`path: "aws_secrets_manager"`), preventing
  leakage of credentials, secret IDs, version selectors, or response bodies.
- Returned secret bytes are preserved verbatim (no trimming; binary payloads
  retain NUL, CRLF, trailing newlines, and arbitrary bytes).
- Production Rust enforces HTTPS-only transport via `rustls` (`aws-lc-rs`) and
  deliberately ignores endpoint overrides (no custom endpoint env var or HTTP
  fallback).

## Scoped Runtime Cost

`CoreLive.get_secret` allocates a scoped temporary Core runtime per secret
lookup and shuts it down on every exit path (normal return, validation error,
cancellation, or transport failure). Profile loading typically resolves 1–4
secrets during client startup rather than on the hot RPC path.

## Tested Platforms & Optional AWS Smoke Check

- **Verified:** macOS `arm64` on Blood `0.0.30` with Core pin `v0.1.0-core.1`
  (hermetic unit/property tests, native `core-ffi` validation & cleanup tests,
  and real ephemeral TLS/mTLS `temporal server start-dev` integration tests).
- **Not yet tested in CI:** Linux `arm64`/`x64`, macOS `x64`, and live AWS
  Secrets Manager API calls.

To run an optional isolated smoke test against a real AWS account and Temporal
Cloud namespace (API key or mTLS), export temporary STS credentials and your
profile environment variables, then run your binary with the production `provide`
stack shown above:

```sh
export AWS_ACCESS_KEY_ID="..."
export AWS_SECRET_ACCESS_KEY="..."
export AWS_SESSION_TOKEN="..."
export AWS_REGION="us-east-1"
export TEMPORAL_PROFILE="cloud"
export TEMPORAL_EXT_AWS_SECRETS_MANAGER_API_KEY_ID="path/to/api-key"
# Optional mTLS secrets:
export TEMPORAL_EXT_AWS_SECRETS_MANAGER_TLS_CLIENT_CERT_ID="path/to/client-cert"
export TEMPORAL_EXT_AWS_SECRETS_MANAGER_TLS_CLIENT_KEY_ID="path/to/client-key"
export TEMPORAL_EXT_AWS_SECRETS_MANAGER_TLS_SERVER_CA_CERT_ID="path/to/server-ca"
```
