# Local Development Guide

This guide covers setting up, building, and testing `temporal-sdk-blood` locally. For contribution workflow, architectural invariants, and licensing, see [`CONTRIBUTING.md`](../CONTRIBUTING.md).

## Prerequisites

- **Blood `0.0.30`** (pinned in [`workspace.blood`](../workspace.blood)) and **Clang**. On Linux x86-64, install the pinned compiler with [`scripts/install-blood.sh`](../scripts/install-blood.sh):
  ```sh
  bash scripts/install-blood.sh --version 0.0.30
  export PATH="$HOME/.blood/bin:$PATH"
  ```
- **Temporal CLI** — required only for live server tests, `--live` samples, cross-SDK replay, and `temporalio/features` conformance. [Live CI](../.github/workflows/core-ffi-live.yml) pins `1.10.0` (Linux helper: [`scripts/install-temporal-cli.sh`](../scripts/install-temporal-cli.sh)).
- **Rust, Cargo, and a C toolchain** — required only when modifying `pkg/temporal.core/native`, rebuilding the core static library from source, or running the Rust cross-replay harness.
- **Optional tools:**
  - **JDK 21+** for TLA+ TLC model checking (`scripts/run-formal.sh`, TLC `1.7.4`).
  - **Go `1.26.0`** for the Go cross-replay harness (`tests/cross_replay/go_harness`) and tracing peer (`tests/features_harness/tracing_peer`).
  - **Docker** if running Linux CI suites from macOS via [`scripts/run-all-harnesses.sh`](../scripts/run-all-harnesses.sh) (default image: `blood-linux-runner:latest`).

See [`COMPATIBILITY.md`](../COMPATIBILITY.md) for the authoritative version pins.

## Getting Started

```sh
blood --version
blood pkg fetch
blood check --all-errors
blood lint
```

## Fast Inner Loop

Use incremental Blood commands while iterating:

```sh
blood check --all-errors --format=compact
blood test -k <name> --fail-fast
blood test --failed
blood lint --fix
```

Property fuzzing and deterministic VM trace/replay:

```sh
blood test --tag property --fuzz 50
blood test --trace <TEST>
blood test --replay <TOKEN>
```

Offline compiler navigation (prefer these over guessing stdlib signatures):

```sh
blood map --sig 'std.*'
blood map pkg/temporal
blood show --sig <symbol>
blood guide std
```

## Before Submitting a PR

[`scripts/run-all-harnesses.sh`](../scripts/run-all-harnesses.sh) is the unified local runner for repository CI suites. It runs natively on Linux when `blood` is on `PATH`, or inside Docker (`BLOOD_DOCKER_IMAGE`, default `blood-linux-runner:latest`) on macOS.

```sh
# List available suites and preview execution mode without running
bash scripts/run-all-harnesses.sh --list
bash scripts/run-all-harnesses.sh --dry-run --ci --trybuild --parity

# Standard pre-PR checks (repo invariants + CI + trybuild + parity)
bash scripts/check-repo-invariants.sh
bash scripts/run-all-harnesses.sh --ci --trybuild --parity

# Inspect and run standalone hermetic samples
bash scripts/run-samples.sh --list
bash scripts/run-samples.sh --hermetic
```

> [!TIP]
> Override Docker/native selection in `scripts/run-all-harnesses.sh` with `--docker` or `--native`, and customize paths with `BLOOD_DOCKER_IMAGE`, `BLOOD_TOOLCHAIN_DIR`, `BLOOD_PKG_CACHE`, `BLOOD_TEMPORAL_CLI_CACHE`, or `BLOOD_BIN`.

`--ci` runs `scripts/run-samples.sh --check`, `scripts/check-compatibility.sh`, `blood check --all-errors`, `blood lint`, VM tests, property fuzzing (`--fuzz 50`), `--release`, `--release --guard`, and the offline external consumer smoke test (`scripts/release-consumer-smoke.sh`).

## Specialized Suites

| Task / Suite | Command | Requirements |
|---|---|---|
| Sample manifest & contract validation | `bash scripts/run-samples.sh --check` | Pure check (no Blood build) |
| Standalone sample discovery | `bash scripts/run-samples.sh --list` | Pure check |
| Standalone hermetic samples | `bash scripts/run-samples.sh --hermetic` | Blood toolchain |
| Standalone live samples | `bash scripts/run-samples.sh --live` | Core staticlib + Temporal CLI |
| Core FFI (offline) | `bash scripts/run-all-harnesses.sh --core-ffi` | Core staticlib |
| Live dev-server E2E + sample-live | `bash scripts/run-all-harnesses.sh --live` | Core staticlib + Temporal CLI |
| `temporalio/features` conformance | `bash scripts/run-all-harnesses.sh --features` | Core staticlib + Temporal CLI |
| Cross-SDK replay (Rust, Blood, Go) | `bash scripts/run-all-harnesses.sh --cross-replay` | Core staticlib + Temporal CLI + Rust (Go for sample comparison) |
| Sanitizers (TSan, ASan, UBSan, guard) | `bash scripts/run-all-harnesses.sh --sanitizers` | Blood + Clang + Core staticlib |
| Formal TLA+ model checking | `bash scripts/run-all-harnesses.sh --formal` | JDK 21+ (downloads pinned TLC `1.7.4`) |
| Compile-fail SDK invariants | `bash scripts/run-all-harnesses.sh --trybuild` | Blood toolchain (offline) |
| `PARITY.md` integrity & self-tests | `bash scripts/run-all-harnesses.sh --parity` | Blood/shell (see [`scripts/check-parity.sh`](../scripts/check-parity.sh)) |
| History corpus replay | `bash scripts/run-all-harnesses.sh --history-corpus` | Blood toolchain + network for pinned corpus |
| Omes load smoke | `bash scripts/run-all-harnesses.sh --omes` | Core staticlib + Temporal CLI + Go |
| Opt-in preview server probes | `bash scripts/run-preview-server.sh --help` | Target preview Temporal CLI/Server |

All flags supported by `scripts/run-features.sh`, `scripts/cross-replay.sh`, `scripts/run-samples.sh`, and `scripts/run-preview-server.sh` can be viewed with `--help`.

## Core Native Bridge Development (`pkg/temporal.core/native`)

Pure Blood packages (`pkg/temporal`) never need Rust, Cargo, or native libraries. Only work touching `pkg/temporal.core` needs `libtemporalio_sdk_core_c_bridge.a`.

### Prebuilt Archives

[`pkg/temporal.core/package.blood`](../pkg/temporal.core/package.blood) pins `Ffi.archives` to published, SHA-256 verified release archives (`v0.1.0-core`). For manual or offline staging without Rust or Cargo, use [`scripts/fetch-core.sh`](../scripts/fetch-core.sh) or `TEMPORAL_CORE_LIB_DIR` as documented in [`docs/prebuilt-binaries.md`](prebuilt-binaries.md).

### Building from Source

When editing `pkg/temporal.core/native` or testing against a custom `third_party/sdk-rust` commit:

```sh
git submodule update --init third_party/sdk-rust
bash scripts/build-core.sh --check
bash scripts/build-core.sh
```

`scripts/build-core.sh` verifies the pinned submodule commit and vendored C header SHA-256, builds with `cargo --locked`, and stages `pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a`.

> [!WARNING]
> [`scripts/use-local-core-archive.sh`](../scripts/use-local-core-archive.sh) **modifies tracked `pkg/temporal.core/package.blood`** by clearing `Ffi.archives` so Blood links the locally staged staticlib instead of fetching a published archive. Outside CI (`CI=true`), it refuses to run without `--force`. Revert `pkg/temporal.core/package.blood` before committing unless you intend to change the archive pins.
