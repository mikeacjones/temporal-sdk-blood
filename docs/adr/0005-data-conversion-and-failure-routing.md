# ADR 0005: Data Conversion, Zero-Derive Plain DTOs, and Failure Routing

- **Status:** Accepted
- **Date:** 2026-12-16
- **Deciders:** `temporal-sdk-blood` maintainers

## Context

Temporal SDKs must serialize arbitrary domain values across workflow, activity, child workflow, Nexus, and client boundaries while supporting custom codecs (encryption, compression, remote codec servers), payload size limits, external claim-check storage, and strict separation between application failures and workflow task failures.

## Decision

1. **Canonical Temporal API Names & Native Time Types:**
   - Use canonical Temporal method names (`execute_activity`, `start_activity`, `start_workflow`, `execute_workflow`, `result`, `signal`, `signal_with_start`, `query`, `start_update`, `execute_update`, `start_update_with_start`, `execute_update_with_start`, `with_memo`, `terminate`, `to_payload`, `from_payload`, `to_payloads`, `from_payloads`) and native `std.time.Duration` / `std.time.Timestamp`.
   - Never introduce `_json`, `_proto`, `_values`, `_raw`, `_ref_json`, or `_ref_proto` suffix families on operational APIs.
2. **Zero-Derive Plain DTOs + Explicit Codec Derives:**
   - Plain non-recursive Blood structs and enums work directly across derived workflows, activities, child workflows, and `.target()` `Client` calls with **zero serialization derives** (no `@derive(temporal.Data)` or `@derive(std.Json)` required).
   - Dynamic/untyped APIs, generated `SignalRef`/`QueryRef`/`UpdateRef` handles, raw `WorkflowRef`/`ActivityRef`, and custom converters use standalone `@derive(temporal.Data)` (never requiring `std.Json` alongside it) or `@derive(temporal.ProtoData)` (`json/protobuf` default, decoding both `json/protobuf` and `binary/protobuf`).
3. **Three-Layer Data Conversion Pipeline:**
   - **Layer 1 (`PayloadConverter`):** Synchronous, deterministic conversion inside/outside workflows.
   - **Layer 2 (`PayloadCodec`):** Asynchronous/host-side encoding (`Identity`, `Zlib`, `Gzip`, `ChaCha20Poly1305`, `Remote`) executed strictly outside the workflow carrier (`HeaderCodec` preserves `"_tracer-data"` readability by default).
   - **Layer 3 (`PayloadSizeLimits` & `ExternalStorageDriver`):** 512 KiB warn / 2 MiB error checks and optional claim-check offloading (`pkg/temporal.storage`).
4. **Core-SDK Two-Tier Failure Routing:**
   - `temporal.Failure` (subject to `FailureRoutingPolicy`) fails or cancels the **Workflow Execution**.
   - Panics, `PayloadError`, codec errors, and nondeterminism errors fail only the **Workflow Task** so workers can retry after a bug fix without terminating in-flight workflows.

## Consequences

- Everyday workflow and activity DTOs are plain Blood structs with zero derive noise.
- Encryption, compression, remote codec servers, and external storage plug cleanly into the pipeline without compromising workflow determinism.
