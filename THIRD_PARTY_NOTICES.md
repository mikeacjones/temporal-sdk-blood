# Third-Party Notices

`temporal-sdk-blood` is licensed under the MIT License (see [LICENSE](LICENSE)).

This repository and its optional native bridge artifacts (`pkg/temporal.core`) incorporate or depend on the following third-party open-source software:

## 1. Temporal Rust Core SDK (`temporalio/sdk-rust`)

- **Component:** `third_party/sdk-rust` git submodule (`temporalio-sdk-core` `0.13.0`, `temporalio-protos` `0.13.0`, `temporalio-client` `1.4.0`, `temporalio-common` `1.4.0`, and `temporalio-sdk-core-c-bridge` `0.1.0`) and vendored C header `pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h`
- **Pinned Revision:** `5aee6c924f036acff448acb07422745c7e348a95`
- **Repository:** <https://github.com/temporalio/sdk-rust>
- **License:** MIT
- **Copyright:** Copyright (c) Temporal Technologies Inc.

Transitive Rust crate dependencies compiled into the optional native `libtemporal_blood_core.a` static library are locked in `pkg/temporal.core/native/Cargo.lock` (`anyhow`, `async-trait`, `crossbeam-utils`, `futures-util`, `http`, `libc`, `prost`, `rand`, `rand_pcg`, `serde`, `serde_json`, `tokio`, `tokio-stream`, `tokio-util`, `tonic`, `tracing`, `url`, `xz2`, and their transitive crates, licensed under permissive licenses compatible with `MIT` / `Apache-2.0` / `BSD` / `ISC` / `Zlib` / `MPL-2.0`). Pure-Blood consumers depending only on `pkg/temporal` (`caps: []`) do not link any Rust or C code.

## 2. Temporal API & Core Protocol Definitions

- **Component:** Wire compatibility with Temporal API (`temporal.api.*`) and Core SDK (`coresdk.*`) Protobuf schemas implemented in `pkg/temporal/`
- **Repository:** <https://github.com/temporalio/api>
- **License:** MIT
- **Copyright:** Copyright (c) Temporal Technologies Inc.

## 3. Blood Programming Language & `verify` Package

- **Component:** Blood toolchain (`0.0.30`) and test-only finite-state verification dependency `verify` (`0.1.0`, locked at `v0.0.30` / `c28f09053cb2fdabfd3bd6ee6aa8222ad3614309` in `package.lock`)
- **Repository:** <https://github.com/anomalyco/blood>
- **License:** MIT
- **Copyright:** Copyright (c) 2026 Anomaly
