# Contributing to `temporal-sdk-blood`

Thank you for your interest in contributing to **Temporal Blood SDK** (`temporal-sdk-blood`)!

> [!WARNING]
> **Unofficial pre-alpha project.** `temporal-sdk-blood` is a community-built SDK and is not maintained, supported, or endorsed by Temporal Technologies. Both this SDK and the [Blood programming language](https://blood-lang.org) are in early pre-alpha and will change without backward compatibility.

If you have found a **security vulnerability**, do **not** open a public issue or pull request. Please follow [`SECURITY.md`](SECURITY.md) to report it privately via GitHub Private Vulnerability Reporting.

For bugs and feature ideas, please use the templates in [`.github/ISSUE_TEMPLATE/`](.github/ISSUE_TEMPLATE/).

## How to Contribute

### Reporting Bugs and Requesting Features

- **Bug reports:** Use [`.github/ISSUE_TEMPLATE/bug_report.md`](.github/ISSUE_TEMPLATE/bug_report.md). Include your Blood version (`blood --version`), SDK commit or tag, platform, Temporal Server/CLI version if applicable, and a minimal reproduction.
- **Feature requests:** Use [`.github/ISSUE_TEMPLATE/feature_request.md`](.github/ISSUE_TEMPLATE/feature_request.md). Links to equivalent behavior in official Temporal SDKs (`sdk-rust`, `sdk-go`, `sdk-python`, `sdk-typescript`) and relevant [`PARITY.md`](PARITY.md) rows are very helpful.

### Discussing Architectural Changes

Before opening a large PR or changing public APIs, boundaries, or runtime semantics, please open an issue first to discuss the approach.

Review these design documents before structural work:

- [`docs/architecture.md`](docs/architecture.md) — package boundaries and runtime overview.
- Locked ADRs [`docs/adr/0001`](docs/adr/0001-activities-and-workflow-invocation.md)–[`0006`](docs/adr/0006-patching-and-features-conformance.md):
  - `0001`: Activities, workflows, and typed invocation.
  - `0002`: Stateful workflows and read-only `temporal.workflow.View`.
  - `0003`: Parked carrier runtime and durable handles.
  - `0004`: Selective handle linearity and effect bundles.
  - `0005`: Data conversion, zero-derive plain DTOs, and failure routing.
  - `0006`: Patching, versioning, and `temporalio/features` conformance.
- [`AGENTS.md`](AGENTS.md) — full contributor and coding-agent conventions.

### Repository Conventions

- **Pure core SDK:** `pkg/temporal` MUST stay pure Blood (`caps: []`, zero FFI). Do not add `ffi`, `allow_ffi`, or host capabilities (`Fs`, `Net`, `Clock`, `Random`, `Env`, `Process`) to [`pkg/temporal/package.blood`](pkg/temporal/package.blood).
- **FFI isolation:** All C / `temporalio/sdk-core` FFI belongs inside `pkg/temporal.core`; host env/fs config belongs inside `pkg/temporal.env`; external storage drivers inside `pkg/temporal.storage`; HTTP codec server inside `pkg/temporal.codec_server`.
- **Module size:** Keep every `.blood` file under **1,000 LOC**. Decompose into sibling files in subfolders without adding child `package.blood` manifests.
- **Blood lexicon:** [`blood-lint.json`](blood-lint.json) enables `{"lexicon": true}`. Spell out `options`, `config`, `context` (not `opts`, `cfg`, `ctx`), avoid name stuttering, and keep `blood lint` at 0 warnings and 0 new advice.
- **Docs style:** Keep one home per fact, use ```` ```rust ```` fences for Blood code blocks (never ```` ```blood ````), and use Mermaid diagrams rather than ASCII art.

## Pull Request Workflow

1. **Fork and branch** from `main` using a short, descriptive branch name (for example `feat/...`, `fix/...`, `docs/...`, or `chore/...`).
2. **Keep changes focused** on a single logical task. Avoid unrelated refactors or edits to `PARITY.md` unless the PR changes feature parity.
3. **Follow TDD and testing standards:**
   - Add sibling `*_tests.blood` tests covering happy paths and real failure/boundary paths.
   - Tag `std.Tape` tests with `@tag("property")`; prefer deterministic `provide` layers over fixed sleeps.
   - For user-facing features, add live dev-server E2E coverage (`@tag("live-server", "core-ffi")`) and/or a standalone sample under `samples/` that passes `scripts/run-samples.sh --check`.
4. **Update docs honestly:**
   - Update [`PARITY.md`](PARITY.md) whenever landing, changing, or discovering gaps in Temporal feature parity.
   - Update [`COMPATIBILITY.md`](COMPATIBILITY.md) in the same PR when bumping the Blood toolchain, `temporalio/sdk-core`, or SDK release versions.
5. **Run local preflight checks** before requesting review. See [`docs/development.md`](docs/development.md) for prerequisites, the fast inner loop, and the unified runner (`scripts/run-all-harnesses.sh --ci --trybuild --parity`).
6. **Sign your commits** (`git commit -S`; SSH signing matches existing repository history) and fill out [`.github/pull_request_template.md`](.github/pull_request_template.md).

### PR Checklist

- [ ] Significant changes have a linked issue and align with [`docs/architecture.md`](docs/architecture.md) and ADRs `0001`–`0006`.
- [ ] `pkg/temporal` remains `caps: []` with zero FFI; all `.blood` files stay under 1,000 LOC.
- [ ] Tests cover both success and failure/boundary paths.
- [ ] Local checks pass (`scripts/check-repo-invariants.sh`, `bash scripts/run-all-harnesses.sh --ci --trybuild --parity`, and relevant suites from [`docs/development.md`](docs/development.md)).
- [ ] [`PARITY.md`](PARITY.md), [`COMPATIBILITY.md`](COMPATIBILITY.md), and user-facing docs are updated if needed.
- [ ] Commits are signed and scoped cleanly.

## License

This project is licensed under the [MIT License](LICENSE). By submitting a pull request, you agree that your contributions will be licensed under the same MIT terms.

Because `temporal-sdk-blood` is an unofficial community repository and is not affiliated with Temporal Technologies, **no Temporal corporate CLA is required**.
