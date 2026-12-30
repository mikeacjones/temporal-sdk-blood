# `samples/hello_patching`

Canonical standalone Blood Temporal sample demonstrating the ADR-0006 workflow patching and deterministic replay lifecycle:

- `temporal.workflow.patched("greeting-v2")` gating the transition from `greet_legacy` to `greet_modern`
- Live `MarkerRecorded` (`core_patch`, `patch_id: "greeting-v2"`) verification against `temporal server start-dev`
- Versioned historical fixtures under `histories/` (`v1_pre_patch.json`, `v2_patched.json`)
- Hermetic `Replayer.replay_history_json` coverage proving:
  - Compatible replay of pre-patch v1 history against `greet_patched`
  - Compatible replay of patched v2 history against `greet_patched` and `greet_deprecated` (`deprecate_patch`)
  - `ReplayError.NonDeterminism` rejection on an incompatible command change (`greet_incompatible`)

## Run locally

```sh
temporal server start-dev
cd samples/hello_patching
blood run -- --server 127.0.0.1:7233 --task-queue hello-patching
```

## Verify via harness

```sh
scripts/run-samples.sh --hermetic --sample hello_patching
scripts/run-samples.sh --live --sample hello_patching
```
