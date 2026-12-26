# Prebuilt Native Core Binaries (`pkg/temporal.core`)

`pkg/temporal` is pure Blood (`caps: []`, zero FFI) and never requires native libraries, Rust, or Cargo.

Applications and live integration tests that wire **`pkg/temporal.core`** (`temporal.core.Live`) link `libtemporalio_sdk_core_c_bridge.a` (the static C-bridge wrapper around Temporal's Rust `sdk-core`). To let Blood consumers run live Temporal workers and clients **without installing Rust or Cargo**, tagged releases publish prebuilt, SHA-256 verified archives for macOS and Linux.

> [!NOTE]
> Blood `0.0.28` keeps `package.blood` `ffi: Ffi { ... }` blocks strictly declarative (`c_sources`, `include_dirs`, `lib_dirs`, `libs`, `frameworks`, `ld_flags`) with no arbitrary build or download hooks. Consumers therefore fetch the prebuilt static library with [`scripts/fetch-core.sh`](../scripts/fetch-core.sh), which stages `libtemporalio_sdk_core_c_bridge.a` into `pkg/temporal.core/native/lib/` where `pkg/temporal.core/package.blood` links it automatically.

## Supported Platforms & Release Assets

Each `v*` GitHub Release publishes four deterministic platform archives plus a combined `SHA256SUMS.txt`:

| Platform | Target Triple | Archive Filename | Baseline Compatibility |
|---|---|---|---|
| macOS Apple Silicon (`darwin-arm64`) | `aarch64-apple-darwin` | `libtemporal_blood_core-macos-arm64.tar.gz` | macOS 11.0+ (`MACOSX_DEPLOYMENT_TARGET=11.0`) |
| macOS Intel (`darwin-x86_64`) | `x86_64-apple-darwin` | `libtemporal_blood_core-macos-x86_64.tar.gz` | macOS 11.0+ (`MACOSX_DEPLOYMENT_TARGET=11.0`) |
| Linux x86-64 (`linux-x86_64`) | `x86_64-unknown-linux-gnu` | `libtemporal_blood_core-linux-x86_64.tar.gz` | glibc 2.35+ (Ubuntu 22.04+, Debian 12+) |
| Linux ARM64 (`linux-arm64`) | `aarch64-unknown-linux-gnu` | `libtemporal_blood_core-linux-arm64.tar.gz` | glibc 2.35+ (Ubuntu 22.04+, Debian 12+) |

All four archives are listed in `SHA256SUMS.txt` on the same GitHub Release page.

## Zero-Rust Consumer Quick Start

### 1. Fetch and Verify the Prebuilt Static Library

From the repository root, run:

```sh
scripts/fetch-core.sh
```

With no arguments, `scripts/fetch-core.sh`:

1. Reads the SDK version from [`pkg/temporal.core/package.blood`](../pkg/temporal.core/package.blood) (e.g. `0.1.0` -> `v0.1.0`).
2. Auto-detects the host OS (`Darwin` -> `macos`, `Linux` -> `linux`) and architecture (`arm64`/`aarch64` -> `arm64`, `x86_64`/`amd64` -> `x86_64`).
3. Downloads `SHA256SUMS.txt` and `libtemporal_blood_core-<os>-<arch>.tar.gz` over HTTPS (`--proto '=https' --tlsv1.2`).
4. Verifies the archive's SHA-256 digest before extracting anything, and rejects unsafe tar paths.
5. Verifies the archive's `include/temporal-sdk-core-c-bridge.h` matches the repository's vendored header (preventing C ABI drift).
6. Atomically stages `libtemporal_blood_core.a` and the `libtemporalio_sdk_core_c_bridge.a` symlink into `pkg/temporal.core/native/lib/`.

No Rust, Cargo, or `third_party/sdk-rust` git submodule checkout is required.

### 2. Build and Run with Blood

Once staged, Blood links `pkg/temporal.core` directly using its C toolchain (`clang`):

```sh
blood test --tag core-ffi --skip-tag live-server --fail-fast
blood test --tag live-server --fail-fast
```

### Useful `scripts/fetch-core.sh` Flags

```sh
# Preview resolved tag, platform, download URLs, and destination without downloading
scripts/fetch-core.sh --dry-run

# Fetch a specific release tag
scripts/fetch-core.sh --tag v0.1.0

# Fetch a specific platform archive into a custom directory (for offline/air-gapped staging)
scripts/fetch-core.sh --tag v0.1.0 --os linux --arch x86_64 --dest /opt/temporal-core

# Download from an internal artifact mirror (must host both the tarball and SHA256SUMS.txt)
scripts/fetch-core.sh --tag v0.1.0 --base-url https://artifacts.example.com/temporal-sdk-blood/v0.1.0
```

### Manual Download & Verification

If you prefer to download release assets manually (or stage them in an air-gapped environment):

```sh
TAG="v0.1.0"
ARCHIVE="libtemporal_blood_core-linux-x86_64.tar.gz"
BASE="https://github.com/mikeacjones/temporal-sdk-blood/releases/download/${TAG}"

curl -fsSL --proto '=https' --tlsv1.2 "${BASE}/${ARCHIVE}" -o "${ARCHIVE}"
curl -fsSL --proto '=https' --tlsv1.2 "${BASE}/SHA256SUMS.txt" -o SHA256SUMS.txt

# Linux
grep "  ${ARCHIVE}\$" SHA256SUMS.txt | sha256sum -c -

# macOS
grep "  ${ARCHIVE}\$" SHA256SUMS.txt | shasum -a 256 -c -

# Extract and stage via TEMPORAL_CORE_LIB_DIR (zero Rust/Cargo)
mkdir -p /tmp/temporal-core-prebuilt
tar -xzf "${ARCHIVE}" -C /tmp/temporal-core-prebuilt
TEMPORAL_CORE_LIB_DIR=/tmp/temporal-core-prebuilt/lib scripts/build-core.sh
```

## Archive Layout & Reproducibility

Every archive built by [`scripts/build-core-release.sh`](../scripts/build-core-release.sh) contains:

- `LICENSE`
- `VERSION` (`version`, `tag`, `commit`, `os`, `arch`, `target`)
- `include/temporal-sdk-core-c-bridge.h`
- `include/temporal_blood_bridge.h`
- `lib/libtemporalio_sdk_core_c_bridge.a` (regular file only, zero symlinks)

Archives are packaged deterministically with sorted entries, normalized `uid=0`/`gid=0` ownership, UTC commit timestamps (`SOURCE_DATE_EPOCH`), and `gzip -n -9` (no embedded filename or timestamp).

## Automated Release Process

Prebuilt binaries are built, published, and verified automatically by [`.github/workflows/release-core.yml`](../.github/workflows/release-core.yml).

```mermaid
flowchart LR
    T["Tag push (v*) or workflow_dispatch"] --> B1["build: darwin-arm64 (macos-14)"]
    T --> B2["build: darwin-x86_64 (macos-14 cross)"]
    T --> B3["build: linux-x86_64 (ubuntu-22.04)"]
    T --> B4["build: linux-arm64 (ubuntu-22.04-arm)"]
    B1 --> P["publish (contents: write)\nCombine SHA256SUMS.txt & upload to GitHub Release"]
    B2 --> P
    B3 --> P
    B4 --> P
    P --> V["verify (contents: read)\nDownload assets, sha256sum -c, smoke-test fetch-core.sh"]
```

### Workflow Security Posture

- All GitHub Actions are pinned to full 40-character commit SHAs.
- Top-level permissions are restricted to `contents: read`.
- Only the `publish` job requests `contents: write` to create or update the GitHub Release and upload assets.
- The `verify` job runs after `publish` with read-only permissions, downloads all four tarballs and `SHA256SUMS.txt` from the GitHub Release page, checks every digest, and smoke-tests `scripts/fetch-core.sh`.

### Cutting a Release

1. Update version pins and `COMPATIBILITY.md` (and verify `scripts/check-compatibility.sh`).
2. Publish the native core release archives (via `workflow_dispatch` with `publish: true` on `release-core.yml`, e.g. `release_tag: v0.1.0-core`), download `SHA256SUMS.txt`, and populate `Ffi.archives` in `pkg/temporal.core/package.blood` using `scripts/update-ffi-archives.sh`.
3. Commit the updated `pkg/temporal.core/package.blood`, then tag and push `vX.Y.Z`:
   ```sh
   git tag -a v0.1.0 -m "Release v0.1.0"
   git push origin v0.1.0
   ```
4. `.github/workflows/release-core.yml` builds all four platform tarballs, generates `SHA256SUMS.txt`, uploads them to the `v0.1.0` GitHub Release, and runs the `verify` job.

### Manual Dry-Run or Republish (`workflow_dispatch`)

You can trigger `Release Core Binaries` manually from the GitHub Actions UI or `gh workflow run`:

- **Dry-run build only** (uploads workflow artifacts without touching GitHub Releases): leave `publish` unchecked (`false`).
- **Republish assets to an existing or new tag**: set `release_tag` (e.g. `v0.1.0`) and set `publish` to `true`.

## Building from Source (Fallback)

If you are targeting an unlisted platform or developing against a custom `third_party/sdk-rust` revision, build locally with Rust and Cargo:

```sh
git submodule update --init third_party/sdk-rust
scripts/build-core.sh
```

To package a deterministic release archive locally:

```sh
SDK_RELEASE_TAG=v0.1.0 scripts/build-core-release.sh
```
