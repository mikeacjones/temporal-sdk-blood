use std::{
    env, fs,
    path::{Path, PathBuf},
};

const UPSTREAM_MODULES: &[&str] = &[
    "client",
    "envconfig",
    "metric",
    "random",
    "runtime",
    "testing",
    "worker",
];

fn main() {
    println!("cargo:rerun-if-changed=build.rs");

    let manifest_dir = PathBuf::from(
        env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR must be set by Cargo"),
    );
    let upstream_src_dir = manifest_dir.join("../../../third_party/sdk-rust/crates/sdk-core-c-bridge/src");
    let upstream_lib_rs = upstream_src_dir.join("lib.rs");

    println!("cargo:rerun-if-changed={}", upstream_lib_rs.display());
    for module in UPSTREAM_MODULES {
        let mod_path = upstream_src_dir.join(format!("{module}.rs"));
        assert!(
            mod_path.is_file(),
            "missing upstream sdk-core-c-bridge module: {}",
            mod_path.display()
        );
        println!("cargo:rerun-if-changed={}", mod_path.display());
    }

    let source = fs::read_to_string(&upstream_lib_rs).unwrap_or_else(|err| {
        panic!(
            "failed to read upstream bridge root {}: {err}",
            upstream_lib_rs.display()
        )
    });

    let generated = rewrite_upstream_root(&source, &upstream_src_dir);

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR must be set by Cargo"));
    let out_file = out_dir.join("upstream_bridge_root.rs");
    fs::write(&out_file, generated).unwrap_or_else(|err| {
        panic!("failed to write {}: {err}", out_file.display());
    });
}

fn rewrite_upstream_root(source: &str, upstream_src_dir: &Path) -> String {
    // Strip the leading crate-level `#![allow(...)]` attribute because `include!()`
    // cannot contain inner attributes (re-declared at the top of `src/lib.rs`).
    let body = strip_leading_inner_allow(source);

    let mut rewritten = String::with_capacity(body.len() + 1024);
    let mut found_modules = [false; UPSTREAM_MODULES.len()];
    let mut skip_next_mod_tests = false;

    for line in body.lines() {
        let trimmed = line.trim();

        // Omit upstream's `#[cfg(test)] mod tests;` which requires upstream-only
        // dev-dependencies (`base64`, `thiserror`) and spawns ephemeral servers.
        if trimmed == "#[cfg(test)]" {
            skip_next_mod_tests = true;
            continue;
        }
        if skip_next_mod_tests {
            if trimmed == "mod tests;" {
                skip_next_mod_tests = false;
                continue;
            }
            // Not `mod tests;`; preserve the `#[cfg(test)]` attribute we held back.
            rewritten.push_str("#[cfg(test)]\n");
            skip_next_mod_tests = false;
        }

        let mut matched = false;
        for (idx, module) in UPSTREAM_MODULES.iter().enumerate() {
            let decl = format!("pub mod {module};");
            if trimmed == decl {
                let mod_path = upstream_src_dir.join(format!("{module}.rs"));
                let mod_path_str = mod_path
                    .to_str()
                    .expect("upstream module path must be valid UTF-8");
                rewritten.push_str(&format!("#[path = {mod_path_str:?}]\npub mod {module};\n"));
                found_modules[idx] = true;
                matched = true;
                break;
            }
        }
        if !matched {
            rewritten.push_str(line);
            rewritten.push('\n');
        }
    }

    for (idx, module) in UPSTREAM_MODULES.iter().enumerate() {
        assert!(
            found_modules[idx],
            "upstream sdk-core-c-bridge/src/lib.rs missing expected `pub mod {module};` declaration"
        );
    }

    rewritten
}

fn strip_leading_inner_allow(source: &str) -> &str {
    let trimmed_start = source.trim_start();
    if !trimmed_start.starts_with("#![allow(") {
        return source;
    }
    let close_idx = trimmed_start
        .find(")]")
        .expect("unterminated leading `#![allow(...)]` in upstream sdk-core-c-bridge/src/lib.rs");
    &trimmed_start[close_idx + 2..]
}
