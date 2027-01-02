#![allow(
    // Upstream sdk-core-c-bridge uses narrow `unsafe` blocks inside `pub extern "C" fn`
    // entry points rather than marking every C ABI function `unsafe`.
    clippy::not_unsafe_ptr_arg_deref,
)]

//! Same-crate staticlib wrapper around `temporalio-sdk-core-c-bridge` with
//! private Blood extensions.
//!
//! `build.rs` rewrites upstream `third_party/sdk-rust/crates/sdk-core-c-bridge/src/lib.rs`
//! module declarations to `#[path = "..."]` references inside `OUT_DIR/upstream_bridge_root.rs`
//! so every `temporal_core_*` C ABI symbol, runtime ownership invariant, and crate-private
//! bridge type (`Runtime`, `Connection`, `UserDataHandle`, `catch_panic`) is compiled directly
//! into this crate with zero modifications to the pinned `third_party/sdk-rust` submodule.

include!(concat!(env!("OUT_DIR"), "/upstream_bridge_root.rs"));

pub mod connect;
pub mod secrets;
pub mod tls_policy;
pub mod tracer;
