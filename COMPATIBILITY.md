# Compatibility Matrix

This document is the authoritative version compatibility map for **`temporal-sdk-blood`**, recording supported combinations of SDK versions, Blood compiler toolchains, pinned `temporalio/sdk-core` (`third_party/sdk-rust`) revisions, Temporal Server / CLI versions, and prebuilt native core artifacts.

> [!WARNING]
> Both `temporal-sdk-blood` and the Blood programming language are in early pre-alpha development. APIs, ABI boundaries, and toolchain requirements may change without backward compatibility.

## SDK Release Matrix

| SDK Version | Blood Toolchain | `temporalio/sdk-core` (`third_party/sdk-rust`) | Temporal Server / CLI | Support Status |
|---|---|---|---|---|
| `0.1.0` (`main`) | `0.0.28` | `temporalio-sdk-core` `0.13.0` (`604a6201278458fe01a76e86ec8efcaa353ba2f4`) | `default` (`Core.start_dev_server` / `TEMPORAL_CLI_PATH`) | `pre-alpha` (active development) |
| `v0.1.0-alpha.2` | `0.0.28` | `temporalio-sdk-core` `0.13.0` (`604a6201278458fe01a76e86ec8efcaa353ba2f4`) | `default` (`Core.start_dev_server` / `TEMPORAL_CLI_PATH`) | `pre-alpha` (WorkerOptions and sample migration) |
| `v0.1.0-alpha.1` | `0.0.28` | `temporalio-sdk-core` `0.13.0` (`604a6201278458fe01a76e86ec8efcaa353ba2f4`) | `default` (`Core.start_dev_server` / `TEMPORAL_CLI_PATH`) | `pre-alpha` (initial GA-feature release) |

### Pins for `main` and `v0.1.0-alpha.2`

- The SDK packages under `pkg/` retain version `0.1.0`. All 16 sample manifests pin their Git dependencies to `v0.1.0-alpha.2` and grant `temporal.core` only `.Scheduler`. See the [changelog](CHANGELOG.md) for release details.
- **Blood toolchain (`0.0.28`):** Pinned in `workspace.blood` (`toolchain: "0.0.28"`), `.github/workflows/ci.yml` (`BLOOD_VERSION: "0.0.28"`), and `package.lock` (`refs/tags/v0.0.28` for `verify`).
- **`temporalio/sdk-core` (`third_party/sdk-rust`):**
  - Git submodule commit: `604a6201278458fe01a76e86ec8efcaa353ba2f4` (also enforced in `scripts/build-core.sh`, along with vendored C header SHA-256 `11cd4b7aa5aa22ab9c8cb69cafe7bbaea2d4df6845e28d6951b6f03a60c20e70`).
  - Locked crate versions (`pkg/temporal.core/native/Cargo.toml` and `pkg/temporal.core/native/Cargo.lock`): `temporalio-sdk-core =0.13.0`, `temporalio-protos =0.13.0`, `temporalio-client 1.4.0`, `temporalio-common 1.4.0`, and wrapper package `temporalio-sdk-core-c-bridge-staticlib 0.1.0` (compiling upstream `temporalio-sdk-core-c-bridge 0.1.0`).
- **Temporal Server / CLI:** Live integration tests (`pkg/temporal.integration/live_server_tests.blood`, `@tag("live-server", "core-ffi")`), standalone contract samples (`scripts/run-samples.sh --live`), and cross-SDK comparisons (`scripts/compare-sample-histories.sh`) are verified against Temporal CLI `1.10.0` (CI Linux amd64 SHA-256 pinned in `.github/workflows/{core-ffi-live,cross-replay}.yml`) and `1.10.1` (Server `1.32.2`) locally, or `Core.start_dev_server` with `download_version: "default"`.
- **Cross-SDK Reference Toolchains (`tests/cross_replay/`):**
  - **Rust reference SDK:** Pinned `third_party/sdk-rust` commit `604a6201278458fe01a76e86ec8efcaa353ba2f4` (`temporalio-sdk 1.4.0`, `temporalio-sdk-core 0.13.0`, `temporalio-protos 0.13.0`, locked in `tests/cross_replay/rust_harness/Cargo.lock`).
  - **Go reference SDK:** Pinned `go.temporal.io/sdk v1.53.0` (`go 1.26.0` minimum in `tests/cross_replay/go_harness/go.mod`, checksums locked in `tests/cross_replay/go_harness/go.sum`).

### Support Status Definitions

- **`pre-alpha`:** Active early development on `main`; breaking changes may land without deprecation or backward compatibility.
- **`active`:** Supported release receiving bug fixes and security updates (applies once tagged releases are published).
- **`EOL`:** End-of-life release no longer receiving fixes or updates.

## Prebuilt Native Core Artifacts Matrix

`pkg/temporal` is pure Blood (`caps: []`, zero FFI). Applications that use `temporal.core.Runtime` link `libtemporalio_sdk_core_c_bridge.a`. The `Ffi.archives` entries in [the core manifest](pkg/temporal.core/package.blood) pin the native downloads and SHA-256 digests to [`v0.1.0-core`](https://github.com/mikeacjones/temporal-sdk-blood/releases/tag/v0.1.0-core) independently of the SDK release tag. You can also build the library from `third_party/sdk-rust` with `scripts/build-core.sh` or stage a verified archive with `TEMPORAL_CORE_LIB_DIR`.

| Target Triple | Platform | Archive Filename (`scripts/build-core-release.sh`) | Status |
|---|---|---|---|
| `aarch64-unknown-linux-gnu` | Linux ARM64 (glibc) | `libtemporal_blood_core-linux-arm64.tar.gz` | Pinned to `v0.1.0-core` |
| `x86_64-unknown-linux-gnu` | Linux x86-64 (glibc) | `libtemporal_blood_core-linux-x86_64.tar.gz` | Pinned to `v0.1.0-core` |
| `aarch64-apple-darwin` | macOS Apple Silicon (arm64) | `libtemporal_blood_core-macos-arm64.tar.gz` | Pinned to `v0.1.0-core` |
| `x86_64-apple-darwin` | macOS Intel (x86_64) | `libtemporal_blood_core-macos-x86_64.tar.gz` | Pinned to `v0.1.0-core` |

### Archive Layout & Verification (`SHA256SUMS.txt`)

Each archive contains regular files only (no symlinks):

- `LICENSE`
- `VERSION` (`version`, `tag`, `commit`, `os`, `arch`, `target`)
- `include/temporal-sdk-core-c-bridge.h`
- `include/temporal_blood_bridge.h`
- `lib/libtemporalio_sdk_core_c_bridge.a` (regular file only, zero symlinks)

When consuming published release artifacts directly, verify the archive digest against `SHA256SUMS.txt` before extracting or staging:

```sh
# Linux
grep "  libtemporal_blood_core-linux-x86_64.tar.gz\$" SHA256SUMS.txt | sha256sum -c -

# macOS
grep "  libtemporal_blood_core-macos-arm64.tar.gz\$" SHA256SUMS.txt | shasum -a 256 -c -
```

After verifying and extracting the archive, stage the prebuilt static library without invoking Rust or Cargo:

```sh
TEMPORAL_CORE_LIB_DIR=/path/to/extracted/lib scripts/build-core.sh
```

## Upgrade & Toolchain Policy

Every toolchain upgrade, `sdk-core` bump, or SDK release must update `COMPATIBILITY.md` in the same pull request and pass the automated drift check (`scripts/check-compatibility.sh`):

1. **Blood Toolchain Upgrades:**
   - Update the Blood pin atomically across `workspace.blood` (`toolchain`), `.github/workflows/ci.yml` (`BLOOD_VERSION`), `package.lock` (when locked workspace test dependencies change), `README.md`, and `COMPATIBILITY.md`.
   - Apply compiler-assisted source migrations across the workspace using:
     ```sh
     blood rewrite --to <ver> --from <prev>
     ```
   - Verify with `blood check --all-errors`, `blood lint`, the VM/property/release/guard test lanes, and `scripts/check-compatibility.sh`.
2. **`temporalio/sdk-core` (`third_party/sdk-rust`) Bumps:**
   - Advance the `third_party/sdk-rust` git submodule commit, sync `pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h`, update `pkg/temporal.core/native/Cargo.toml` / `Cargo.lock`, update `EXPECTED_SUBMODULE_COMMIT` and `EXPECTED_HEADER_SHA256` in `scripts/build-core.sh`, update `docs/research/sdk-core-c-bridge-abi.md` for any C ABI changes, and record the new commit SHA and `temporalio-sdk-core` crate version in `COMPATIBILITY.md`.
   - Verify with `scripts/build-core.sh --check`, `scripts/build-core-test.sh`, `scripts/check-compatibility.sh`, and the Core FFI / live dev-server test suites.
3. **SDK Releases & Automated Drift Enforcement:**
   - When bumping the SDK version (`pkg/temporal/package.blood`, `pkg/temporal.core/package.blood`, and workspace packages) or cutting a tagged release, record the new release row (including tested Temporal Server / CLI version and support status transitions between `pre-alpha`, `active`, and `EOL`) in the [SDK Release Matrix](#sdk-release-matrix).
   - Run `scripts/check-compatibility.sh` (tested by `scripts/check-compatibility-test.sh`) to verify that `COMPATIBILITY.md` stays linked from `README.md` and matches the live Blood toolchain, SDK package versions, and `third_party/sdk-rust` submodule pin.
