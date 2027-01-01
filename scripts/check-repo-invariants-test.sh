#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHECK_INVARIANTS="${REPO_ROOT}/scripts/check-repo-invariants.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/temporal-check-repo-invariants-test.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# Poisoned blood/cargo/rustc shims prove check-repo-invariants.sh stays strictly hermetic.
POISON_BIN="${TMP_ROOT}/poison-bin"
TOOL_SENTINEL="${TMP_ROOT}/forbidden-tool-invoked"
mkdir -p "${POISON_BIN}"
for forbidden in blood cargo rustc; do
  cat >"${POISON_BIN}/${forbidden}" <<EOF
#!/usr/bin/env bash
touch "${TOOL_SENTINEL}"
printf 'ERROR: %s must not be invoked by check-repo-invariants.sh\n' "${forbidden}" >&2
exit 99
EOF
  chmod +x "${POISON_BIN}/${forbidden}"
done
export PATH="${POISON_BIN}:${PATH}"

PASS_COUNT=0

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass_test() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$*"
}

assert_fails_with() {
  local label="$1"
  local expected_pattern="$2"
  shift 2

  local stderr_file="${TMP_ROOT}/stderr.log"
  local rc=0
  "$@" >/dev/null 2>"${stderr_file}" || rc=$?
  if [ "${rc}" -eq 0 ]; then
    fail_test "${label}: expected non-zero exit code, got 0"
  fi
  if ! grep -qiE -- "${expected_pattern}" "${stderr_file}"; then
    printf '%s\n' '--- captured stderr ---' >&2
    cat "${stderr_file}" >&2
    printf '%s\n' '-----------------------' >&2
    fail_test "${label}: stderr did not match '${expected_pattern}'"
  fi
  pass_test "${label}"
}

make_minimal_fixture() {
  local dir="$1"
  mkdir -p \
    "${dir}/pkg/temporal/runtime" \
    "${dir}/pkg/temporal/core_proto" \
    "${dir}/pkg/temporal.worker"

  cat >"${dir}/pkg/temporal/activation.blood" <<'EOF'
namespace temporal.activation

pub enum WorkflowCommand {
    StartTimer {
        seq: u32,
        start_to_fire_timeout_ms: u64,
        user_metadata: Option<str> = .None,
    },
    ScheduleLocalActivity {
        seq: u32,
        activity_id: str,
        record_arguments_in_marker: bool = false,
        user_metadata: Option<str> = .None,
    },
}

pub enum WorkflowActivationCompletion {
    Successful {
        run_id: str,
        commands: Vec<WorkflowCommand>,
        versioning_behavior: u32 = 0,
    },
    Failed {
        run_id: str,
        failure: str,
        force_cause: u32 = 0,
    },
}
EOF

  cat >"${dir}/pkg/temporal/runtime/engine_storage_outbound.blood" <<'EOF'
namespace temporal.workflow

pub fn store_completion_external_payloads(
    move commands: Vec<WorkflowCommand>,
) -> Vec<WorkflowCommand>
    needs { temporal.PayloadCodec }
    fails { temporal.ExternalStorageError }
{
    let out: Vec<WorkflowCommand> = []
    for command in move commands {
        let next = match move command {
            .ScheduleLocalActivity {
                seq,
                activity_id,
                record_arguments_in_marker,
                user_metadata,
            } => .ScheduleLocalActivity {
                seq,
                activity_id: move activity_id,
                record_arguments_in_marker,
                user_metadata: move user_metadata,
            },
            other => move other,
        }
        out.push(move next)
    }
    move out
}

priv fn finalize_outbound_completion_with_storage(
    move completion: WorkflowActivationCompletion,
) -> WorkflowActivationCompletion
    needs { temporal.PayloadCodec }
{
    match move completion {
        .Successful { run_id, commands, versioning_behavior } => .Successful {
            run_id: move run_id,
            commands: move commands,
            versioning_behavior,
        },
        .Failed { run_id, failure, force_cause } => .Failed {
            run_id: move run_id,
            failure: move failure,
            force_cause,
        },
    }
}
EOF

  cat >"${dir}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .StartTimer { seq, start_to_fire_timeout_ms, user_metadata: _ } => .StartTimer {
            seq,
            start_to_fire_timeout_ms,
            user_metadata: move user_metadata,
        },
        .ScheduleLocalActivity {
            seq,
            activity_id,
            record_arguments_in_marker,
            user_metadata: _,
        } => .ScheduleLocalActivity {
            seq,
            activity_id: move activity_id,
            record_arguments_in_marker,
            user_metadata: move user_metadata,
        },
        other => move other,
    }
}
EOF

  cat >"${dir}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_until_nexus_completions(control: u64, wid: u64, expected: u64) {
    let tries: u64 = 0
    while tries < 500 {
        if control.nexus_completions(wid).len() >= expected {
            return
        }
        let _ = try { std.tasks.sleep(5)? }
        tries += 1
    }
}
EOF
}

# 1. --help exits 0 cleanly.
bash "${CHECK_INVARIANTS}" --help >/dev/null || fail_test "--help failed"
pass_test "--help exits 0 cleanly"

# 2. Clean synthetic fixture passes all 3 invariant checks.
CLEAN="${TMP_ROOT}/clean"
make_minimal_fixture "${CLEAN}"
bash "${CHECK_INVARIANTS}" --repo-root "${CLEAN}" >/dev/null || fail_test "clean fixture failed"
pass_test "clean fixture passes all invariant checks"

# 3. Negative: adding a defaulted field to WorkflowCommand without forwarding in rebuilder fails.
OMITTED_FIELD="${TMP_ROOT}/omitted-field"
make_minimal_fixture "${OMITTED_FIELD}"
cat >"${OMITTED_FIELD}/pkg/temporal/runtime/engine_storage_outbound.blood" <<'EOF'
namespace temporal.workflow

pub fn store_completion_external_payloads(
    move commands: Vec<WorkflowCommand>,
) -> Vec<WorkflowCommand> {
    let out: Vec<WorkflowCommand> = []
    for command in move commands {
        let next = match move command {
            .ScheduleLocalActivity {
                seq,
                activity_id,
                user_metadata,
            } => .ScheduleLocalActivity {
                seq,
                activity_id: move activity_id,
                user_metadata: move user_metadata,
            },
            other => move other,
        }
        out.push(move next)
    }
    move out
}

priv fn finalize_outbound_completion_with_storage(
    move completion: WorkflowActivationCompletion,
) -> WorkflowActivationCompletion {
    match move completion {
        .Successful { run_id, commands, versioning_behavior } => .Successful {
            run_id: move run_id,
            commands: move commands,
            versioning_behavior,
        },
        .Failed { run_id, failure, force_cause } => .Failed {
            run_id: move run_id,
            failure: move failure,
            force_cause,
        },
    }
}
EOF
assert_fails_with \
  "omitted defaulted WorkflowCommand field in store_completion_external_payloads fails" \
  "omits declared field .record_arguments_in_marker." \
  bash "${CHECK_INVARIANTS}" --repo-root "${OMITTED_FIELD}"

# 4. Negative: `..` wildcard in attach_command_user_metadata pattern fails.
WILDCARD_PAT="${TMP_ROOT}/wildcard-pat"
make_minimal_fixture "${WILDCARD_PAT}"
cat >"${WILDCARD_PAT}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .StartTimer { seq, start_to_fire_timeout_ms, .. } => .StartTimer {
            seq,
            start_to_fire_timeout_ms,
            user_metadata: move user_metadata,
        },
        other => move other,
    }
}
EOF
assert_fails_with \
  'wildcard .. in attach_command_user_metadata pattern fails' \
  'uses `\.\.` wildcard' \
  bash "${CHECK_INVARIANTS}" --repo-root "${WILDCARD_PAT}"

# 4b. Negative: binding a field in pattern but omitting it in the reconstructed constructor fails.
OMITTED_CTOR="${TMP_ROOT}/omitted-ctor"
make_minimal_fixture "${OMITTED_CTOR}"
cat >"${OMITTED_CTOR}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .ScheduleLocalActivity {
            seq,
            activity_id,
            record_arguments_in_marker,
            user_metadata: _,
        } => .ScheduleLocalActivity {
            seq,
            activity_id: move activity_id,
            user_metadata: move user_metadata,
        },
        other => move other,
    }
}
EOF
assert_fails_with \
  'omitted field in attach_command_user_metadata constructor fails' \
  'constructor for WorkflowCommand\.ScheduleLocalActivity omits declared field `record_arguments_in_marker`' \
  bash "${CHECK_INVARIANTS}" --repo-root "${OMITTED_CTOR}"

# 4c. Negative: unbraced call expression with comma before reconstructed constructor must not truncate constructor checks.
UNBRACED_CALL_CTOR="${TMP_ROOT}/unbraced-call-ctor"
make_minimal_fixture "${UNBRACED_CALL_CTOR}"
cat >"${UNBRACED_CALL_CTOR}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .ScheduleLocalActivity {
            seq,
            activity_id,
            record_arguments_in_marker,
            user_metadata: _,
        } => wrap_command(seq, .ScheduleLocalActivity {
            seq,
            activity_id: move activity_id,
            user_metadata: move user_metadata,
        }),
        other => move other,
    }
}
EOF
assert_fails_with \
  'omitted field inside unbraced call argument constructor fails' \
  'constructor for WorkflowCommand\.ScheduleLocalActivity omits declared field `record_arguments_in_marker`' \
  bash "${CHECK_INVARIANTS}" --repo-root "${UNBRACED_CALL_CTOR}"

# 4d. Negative: qualified enum constructor (`temporal.activation.WorkflowCommand.Variant { ... }`) omitting a defaulted field fails.
QUALIFIED_CTOR="${TMP_ROOT}/qualified-ctor"
make_minimal_fixture "${QUALIFIED_CTOR}"
cat >"${QUALIFIED_CTOR}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .ScheduleLocalActivity {
            seq,
            activity_id,
            record_arguments_in_marker,
            user_metadata: _,
        } => temporal.activation.WorkflowCommand.ScheduleLocalActivity {
            seq,
            activity_id: move activity_id,
            user_metadata: move user_metadata,
        },
        other => move other,
    }
}
EOF
assert_fails_with \
  'qualified enum constructor omitting declared field fails' \
  'constructor for WorkflowCommand\.ScheduleLocalActivity omits declared field `record_arguments_in_marker`' \
  bash "${CHECK_INVARIANTS}" --repo-root "${QUALIFIED_CTOR}"

# 4e. Negative: guarded match arm (`if cond =>`) omitting a declared field in constructor fails.
GUARDED_ARM="${TMP_ROOT}/guarded-arm"
make_minimal_fixture "${GUARDED_ARM}"
cat >"${GUARDED_ARM}/pkg/temporal/runtime/engine_storage_outbound.blood" <<'EOF'
namespace temporal.workflow

pub fn store_completion_external_payloads(
    move commands: Vec<WorkflowCommand>,
) -> Vec<WorkflowCommand> {
    let out: Vec<WorkflowCommand> = []
    for command in move commands {
        let next = match move command {
            .ScheduleLocalActivity {
                seq,
                activity_id,
                record_arguments_in_marker,
                user_metadata,
            } => .ScheduleLocalActivity {
                seq,
                activity_id: move activity_id,
                record_arguments_in_marker,
                user_metadata: move user_metadata,
            },
            other => move other,
        }
        out.push(move next)
    }
    move out
}

priv fn finalize_outbound_completion_with_storage(
    move completion: WorkflowActivationCompletion,
) -> WorkflowActivationCompletion {
    match move completion {
        .Successful { run_id, commands, versioning_behavior } => .Successful {
            run_id: move run_id,
            commands: move commands,
            versioning_behavior,
        },
        .Failed { run_id, failure, force_cause } if force_cause == 38 => .Failed {
            run_id: move run_id,
            failure: move failure,
        },
        .Failed { run_id, failure, force_cause } => .Failed {
            run_id: move run_id,
            failure: move failure,
            force_cause,
        },
    }
}
EOF
assert_fails_with \
  'guarded match arm omitting declared field in constructor fails' \
  'constructor for WorkflowActivationCompletion\.Failed omits declared field `force_cause`' \
  bash "${CHECK_INVARIANTS}" --repo-root "${GUARDED_ARM}"

# 4f. Negative: qualified or `|` or-pattern omitting a declared field fails.
QUALIFIED_OR_PAT="${TMP_ROOT}/qualified-or-pat"
make_minimal_fixture "${QUALIFIED_OR_PAT}"
cat >"${QUALIFIED_OR_PAT}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .ScheduleLocalActivity {
            seq,
            activity_id,
            record_arguments_in_marker,
            user_metadata: _,
        }
        | temporal.activation.WorkflowCommand.ScheduleLocalActivity {
            seq,
            activity_id,
            user_metadata: _,
        } => WorkflowCommand.ScheduleLocalActivity {
            seq,
            activity_id: move activity_id,
            record_arguments_in_marker: false,
            user_metadata: move user_metadata,
        },
        other => move other,
    }
}
EOF
assert_fails_with \
  'qualified or-pattern omitting declared field fails' \
  'pattern for WorkflowCommand\.ScheduleLocalActivity omits declared field `record_arguments_in_marker`' \
  bash "${CHECK_INVARIANTS}" --repo-root "${QUALIFIED_OR_PAT}"

# 4g. Negative: destructuring rebuilder arm that fails to reconstruct the variant fails.
DROPPED_REBUILD="${TMP_ROOT}/dropped-rebuild"
make_minimal_fixture "${DROPPED_REBUILD}"
cat >"${DROPPED_REBUILD}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .ScheduleLocalActivity {
            seq,
            activity_id: _,
            record_arguments_in_marker: _,
            user_metadata: _,
        } => .StartTimer {
            seq,
            start_to_fire_timeout_ms: 1,
            user_metadata: move user_metadata,
        },
        other => move other,
    }
}
EOF
assert_fails_with \
  'destructuring arm that replaces variant instead of reconstructing it fails' \
  'match arm for WorkflowCommand\.ScheduleLocalActivity does not reconstruct WorkflowCommand\.ScheduleLocalActivity' \
  bash "${CHECK_INVARIANTS}" --repo-root "${DROPPED_REBUILD}"

# 4h. Positive: comma-less Blood 0.0.25 match arms (including if/else RHS and guarded arms) pass.
COMMALESS_VALID="${TMP_ROOT}/commaless-valid"
make_minimal_fixture "${COMMALESS_VALID}"
cat >"${COMMALESS_VALID}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match try { move command } {
        .StartTimer { seq, start_to_fire_timeout_ms, user_metadata: _ } if seq == 0 =>
            if start_to_fire_timeout_ms > 0 {
                .StartTimer {
                    seq,
                    start_to_fire_timeout_ms,
                    user_metadata: move user_metadata,
                }
            } else {
                .StartTimer {
                    seq: 0,
                    start_to_fire_timeout_ms: 1,
                    user_metadata: move user_metadata,
                }
            }
        .StartTimer { seq, start_to_fire_timeout_ms, user_metadata: _ } => .StartTimer {
            seq,
            start_to_fire_timeout_ms,
            user_metadata: move user_metadata,
        }
        .ScheduleLocalActivity {
            seq,
            activity_id,
            record_arguments_in_marker,
            user_metadata: _,
        } =>
            .ScheduleLocalActivity {
                seq,
                activity_id: move activity_id,
                record_arguments_in_marker,
                user_metadata: move user_metadata,
            }
        other => move other
    }
}
EOF
bash "${CHECK_INVARIANTS}" --repo-root "${COMMALESS_VALID}" >/dev/null \
  || fail_test "valid comma-less Blood 0.0.25 match arms unexpectedly failed"
pass_test "valid comma-less Blood 0.0.25 match arms pass"

# 4i. Negative: comma-less Blood 0.0.25 match arms do not bleed across newline boundaries (dropped rebuild or omitted field fails).
COMMALESS_DROPPED="${TMP_ROOT}/commaless-dropped"
make_minimal_fixture "${COMMALESS_DROPPED}"
cat >"${COMMALESS_DROPPED}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .StartTimer { seq, start_to_fire_timeout_ms, user_metadata: _ } if seq == 0 => .StartTimer {
            seq: if start_to_fire_timeout_ms > 0 { seq } else { 1 },
            start_to_fire_timeout_ms,
            user_metadata: move user_metadata,
        }
        .ScheduleLocalActivity {
            seq,
            activity_id: _,
            record_arguments_in_marker: _,
            user_metadata: _,
        } => .StartTimer {
            seq,
            start_to_fire_timeout_ms: 1,
            user_metadata: move user_metadata,
        }
        .ScheduleLocalActivity {
            seq,
            activity_id,
            record_arguments_in_marker,
            user_metadata: _,
        } => .ScheduleLocalActivity {
            seq,
            activity_id: move activity_id,
            record_arguments_in_marker,
            user_metadata: move user_metadata,
        }
        other => move other
    }
}
EOF
assert_fails_with \
  'comma-less match arm dropping reconstruction before sibling arm fails' \
  'match arm for WorkflowCommand\.ScheduleLocalActivity does not reconstruct WorkflowCommand\.ScheduleLocalActivity' \
  bash "${CHECK_INVARIANTS}" --repo-root "${COMMALESS_DROPPED}"

COMMALESS_OMITTED="${TMP_ROOT}/commaless-omitted"
make_minimal_fixture "${COMMALESS_OMITTED}"
cat >"${COMMALESS_OMITTED}/pkg/temporal/core_proto/completion_decode.blood" <<'EOF'
namespace temporal.proto

priv fn attach_command_user_metadata(
    move command: temporal.activation.WorkflowCommand,
    move user_metadata: Option<str>,
) -> temporal.activation.WorkflowCommand {
    match move command {
        .StartTimer { seq, start_to_fire_timeout_ms, user_metadata: _ } =>
            if seq > 0 {
                .StartTimer { seq, start_to_fire_timeout_ms, user_metadata: move user_metadata }
            } else {
                .StartTimer { seq: 1, start_to_fire_timeout_ms, user_metadata: move user_metadata }
            }
        .ScheduleLocalActivity {
            seq,
            activity_id,
            user_metadata: _,
        } => .ScheduleLocalActivity {
            seq,
            activity_id: move activity_id,
            user_metadata: move user_metadata,
        }
        other => move other
    }
}
EOF
assert_fails_with \
  'comma-less match arm after unbraced if/else arm omitting declared field fails' \
  'pattern for WorkflowCommand\.ScheduleLocalActivity omits declared field `record_arguments_in_marker`' \
  bash "${CHECK_INVARIANTS}" --repo-root "${COMMALESS_OMITTED}"

# 5. Negative: omitting a defaulted field in WorkflowActivationCompletion rebuilder fails.
OMITTED_COMP="${TMP_ROOT}/omitted-comp"
make_minimal_fixture "${OMITTED_COMP}"
sed 's/versioning_behavior,//g' "${OMITTED_COMP}/pkg/temporal/runtime/engine_storage_outbound.blood" > "${OMITTED_COMP}/pkg/temporal/runtime/engine_storage_outbound.blood.tmp" && mv "${OMITTED_COMP}/pkg/temporal/runtime/engine_storage_outbound.blood.tmp" "${OMITTED_COMP}/pkg/temporal/runtime/engine_storage_outbound.blood"
assert_fails_with \
  "omitted defaulted WorkflowActivationCompletion field fails" \
  "omits declared field .versioning_behavior." \
  bash "${CHECK_INVARIANTS}" --repo-root "${OMITTED_COMP}"

# 6. Negative: unyielded busy-spin polling loop (`while ... && spin < 200_000`) fails.
BUSY_SPIN="${TMP_ROOT}/busy-spin"
make_minimal_fixture "${BUSY_SPIN}"
cat >"${BUSY_SPIN}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

test "bad busy spin" {
    let spin: u64 = 0
    while c.nexus_completions(wid).len() < 5 && spin < 200_000 {
        spin += 1
    }
}
EOF
assert_fails_with \
  "unyielded busy-spin polling loop fails" \
  "unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${BUSY_SPIN}"

# 6b. Negative: unyielded MemoryCoreControl polling loop checking completions inside `while tries < N` body fails.
BODY_POLL_SPIN="${TMP_ROOT}/body-poll-spin"
make_minimal_fixture "${BODY_POLL_SPIN}"
cat >"${BODY_POLL_SPIN}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_without_sleep(control: u64, wid: u64, expected: u64) {
    let tries: u64 = 0
    while tries < 200_000 {
        if control.nexus_completions(wid).len() >= expected {
            return
        }
        tries += 1
    }
}
EOF
assert_fails_with \
  "unyielded body-polled MemoryCoreControl busy-spin loop fails" \
  "unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${BODY_POLL_SPIN}"

# 6c. Negative: non-blocking `try_recv()` and `unyielded` identifier do not satisfy yielded sleep requirement.
TRY_RECV_SPIN="${TMP_ROOT}/try-recv-spin"
make_minimal_fixture "${TRY_RECV_SPIN}"
cat >"${TRY_RECV_SPIN}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

test "try_recv busy spin" {
    let spin: u64 = 0
    while c.nexus_completions(wid).len() < 5 && spin < 200_000 {
        let unyielded = shut_rx.try_recv()
        spin += 1
    }
}
EOF
assert_fails_with \
  "busy-spin loop with non-blocking try_recv() fails" \
  "unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${TRY_RECV_SPIN}"

# 6d. Negative: unyielded `loop { ... }` polling MemoryCoreControl fails.
LOOP_POLL_SPIN="${TMP_ROOT}/loop-poll-spin"
make_minimal_fixture "${LOOP_POLL_SPIN}"
cat >"${LOOP_POLL_SPIN}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_in_loop(control: u64, wid: u64) {
    loop {
        if !control.workflow_completions(wid).is_empty() {
            break
        }
    }
}
EOF
assert_fails_with \
  "unyielded loop { ... } body-polling MemoryCoreControl fails" \
  "unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${LOOP_POLL_SPIN}"

# 6e. Negative: unyielded `for _ in 0..N` body-polling MemoryCoreControl fails, even inside an outer loop that sleeps.
FOR_POLL_SPIN="${TMP_ROOT}/for-poll-spin"
make_minimal_fixture "${FOR_POLL_SPIN}"
cat >"${FOR_POLL_SPIN}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_in_nested_for(control: u64, wid: u64) {
    let outer: u64 = 0
    while outer < 3 {
        for _ in 0..200_000 {
            if !control.activity_completions(wid).is_empty() {
                return
            }
        }
        let _ = try { std.tasks.sleep(5)? }
        outer += 1
    }
}
EOF
assert_fails_with \
  "unyielded for _ in 0..N body-polling loop inside sleeping outer loop fails" \
  "worker_tests\.blood:6: unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${FOR_POLL_SPIN}"

# 6f. Positive: single-evaluation `for item in control.nexus_completions(wid)` iterator header without inner polling passes.
FOR_ITER_HEADER="${TMP_ROOT}/for-iter-header"
make_minimal_fixture "${FOR_ITER_HEADER}"
cat >"${FOR_ITER_HEADER}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

const EMBEDDED_SCRIPT: str = """
while c.nexus_completions(wid).len() < 5 && spin < 200_000:
    spin += 1
"""

test "single-pass completion inspection" {
    let seen: u64 = 0
    for item in control.nexus_completions(wid) {
        if item.len() > 0 {
            seen += 1
        }
    }
}
EOF
bash "${CHECK_INVARIANTS}" --repo-root "${FOR_ITER_HEADER}" >/dev/null \
  || fail_test "single-evaluation for-header over completions or triple-quoted string unexpectedly failed"
pass_test "single-evaluation for iterator header and triple-quoted string literals pass"

# 6g. Negative: unyielded busy-spin loop whose `while` condition contains a `try { ... }` block must still fail.
WHILE_TRY_SPIN="${TMP_ROOT}/while-try-spin"
make_minimal_fixture "${WHILE_TRY_SPIN}"
cat >"${WHILE_TRY_SPIN}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_busy_with_try_header(
    control: view temporal.MemoryCoreControl,
    wid: u64,
    shut_rx: std.sync.Channel<()>,
) {
    while try { shut_rx.try_recv()? } is .Err(_) {
        if control.nexus_completions(wid).len() >= 2 {
            return
        }
    }
}
EOF
assert_fails_with \
  "unyielded busy-spin polling loop with while try { ... } header fails" \
  "unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${WHILE_TRY_SPIN}"

# 6h. Positive: yielded sleeping loop whose `while` condition contains `try { ... }` must pass.
WHILE_TRY_SLEEP="${TMP_ROOT}/while-try-sleep"
make_minimal_fixture "${WHILE_TRY_SLEEP}"
cat >"${WHILE_TRY_SLEEP}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_yielded_with_try_header(
    control: view temporal.MemoryCoreControl,
    wid: u64,
    shut_rx: std.sync.Channel<()>,
) needs { std.tasks.Tasks } {
    while control.nexus_completions(wid).len() < 2 && try { shut_rx.try_recv()? } is .Err(_) {
        match try { std.tasks.sleep(temporal.duration_from_ms(5))? } {
            .Ok(()) | .Err(_) => {},
        }
    }
}
EOF
bash "${CHECK_INVARIANTS}" --repo-root "${WHILE_TRY_SLEEP}" >/dev/null \
  || fail_test "yielded sleeping loop with while try { ... } header unexpectedly failed"
pass_test "yielded sleeping loop with while try { ... } header passes"

# 6i. Negative: unit-variant `while expr is .None { ... }` busy-spin and newline-detached `{}` + `{ sleep }` decoy both fail.
WHILE_IS_NONE_SPIN="${TMP_ROOT}/while-is-none-spin"
make_minimal_fixture "${WHILE_IS_NONE_SPIN}"
cat >"${WHILE_IS_NONE_SPIN}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_is_none_busy(
    control: view temporal.MemoryCoreControl,
    wid: u64,
    shut_rx: std.sync.Channel<()>,
) {
    while shut_rx.try_recv() is .None {
        if control.nexus_completions(wid).len() >= 2 {
            return
        }
    }
}
EOF
assert_fails_with \
  "unit-variant while expr is .None { ... } unyielded busy-spin fails" \
  "unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${WHILE_IS_NONE_SPIN}"

WHILE_IS_NONE_DECOY="${TMP_ROOT}/while-is-none-decoy"
make_minimal_fixture "${WHILE_IS_NONE_DECOY}"
cat >"${WHILE_IS_NONE_DECOY}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_is_none_newline_decoy(
    control: view temporal.MemoryCoreControl,
    wid: u64,
) needs { std.tasks.Tasks } {
    while control.nexus_completions(wid).get_view(0) is .None {}
    {
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    }
}
EOF
assert_fails_with \
  "unit-variant while expr is .None {} followed by newline block fails" \
  "unyielded busy-spin polling loop" \
  bash "${CHECK_INVARIANTS}" --repo-root "${WHILE_IS_NONE_DECOY}"

# 6j. Positive: unit-variant `while expr is .None { ... }` with yielded sleep passes.
WHILE_IS_NONE_SLEEP="${TMP_ROOT}/while-is-none-sleep"
make_minimal_fixture "${WHILE_IS_NONE_SLEEP}"
cat >"${WHILE_IS_NONE_SLEEP}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

priv fn wait_is_none_yielded(
    control: view temporal.MemoryCoreControl,
    wid: u64,
) needs { std.tasks.Tasks } {
    while control.nexus_completions(wid).get_view(0) is .None {
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    }
}
EOF
bash "${CHECK_INVARIANTS}" --repo-root "${WHILE_IS_NONE_SLEEP}" >/dev/null \
  || fail_test "unit-variant while expr is .None { sleep } unexpectedly failed"
pass_test "unit-variant while expr is .None { sleep } passes"

# 6k. Boundary: complex Blood 0.0.25 loop headers (`try/catch`, `if/else`, `match`, `provide`,
#     `is .A { .. } | .B { .. }`, `for Pair { a, b } in try { ... }`, `"${Struct { ... }}"`,
#     `.{ ... }`, `?`/`??`, `br#"..."#`, and nested loops in headers) pass when yielded and fail when unyielded.
COMPLEX_HEADERS_SLEEP="${TMP_ROOT}/complex-headers-sleep"
make_minimal_fixture "${COMPLEX_HEADERS_SLEEP}"
cat >"${COMPLEX_HEADERS_SLEEP}/pkg/temporal.worker/worker_tests.blood" <<'EOF'
namespace temporal.worker

pub struct Pair {
    pub a: u64,
    pub b: u64,
}

pub enum ProbeState {
    A { x: u64 },
    B { y: u64 },
    Done,
}

priv fn wait_with_complex_headers(
    control: view temporal.MemoryCoreControl,
    wid: u64,
    state: ProbeState,
    opt_ready: Option<bool>,
) needs { std.tasks.Tasks } fails { std.NotFound } {
    let _raw_bytes = br#"while c.nexus_completions(wid).len() < 2 { spin += 1 }"#
    while try { control.nexus_completions(wid).get(0)?; false } catch { _ => true } {
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    }
    while if control.nexus_completions(wid).is_empty() { true } else { false } {
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    }
    while match state { .Done => false, _ => control.nexus_completions(wid).len() < 2 } {
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    }
    while state is .A { .. } | .B { .. } && "${Pair { a: 1, b: 2 }}" != "" && (opt_ready ?? { true }) {
        if control.nexus_completions(wid).len() >= 2 {
            break
        }
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    }
    while provide { std.sys.Clock.Fixed } { std.sys.Clock.now() == 0 } && check_ready()? {
        if control.nexus_completions(wid).len() >= 2 {
            break
        }
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    }
    while loop {
        if control.nexus_completions(wid).len() >= 2 {
            break false
        }
        let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
    } {
        break
    }
    for Pair { a, b } in try { [Pair { a: 1, b: 2 }] } {
        if a + b > 0 && control.nexus_completions(wid).len() < 2 {
            let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? }
        }
    }
}
EOF
bash "${CHECK_INVARIANTS}" --repo-root "${COMPLEX_HEADERS_SLEEP}" >/dev/null \
  || fail_test "yielded complex Blood 0.0.25 loop headers unexpectedly failed"
pass_test "yielded complex Blood 0.0.25 loop headers pass"

for case_spec in \
  'try-catch|while try { poll_step()? } catch { _ => true } { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'if-else|while if ready { true } else { !done } { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'match-hdr|while match state { .Done => false, _ => true } { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'is-or-brace|while state is .A { .. } | .B { .. } { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'for-struct-pat|for Pair { a, b } in try { get_pairs()? } { if a < b && control.nexus_completions(wid).len() >= 2 { return } }' \
  'interp-struct|while "${Pair { a: 1, b: 2 }}" != "" { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'anon-dot-brace|while pair == .{ a: 1, b: 2 } && check_ready()? { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'provide-hdr|while provide { std.sys.Clock.Fixed } { true } { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'operand-block-hdr|while { let keep_going = true; keep_going } { if control.nexus_completions(wid).len() >= 2 { return } }' \
  'nested-hdr-loop-spin|while loop { if control.nexus_completions(wid).len() >= 2 { break false } } { let _ = try { std.tasks.sleep(temporal.duration_from_ms(5))? } }'
do
  case_name="${case_spec%%|*}"
  case_code="${case_spec#*|}"
  CASE_DIR="${TMP_ROOT}/complex-spin-${case_name}"
  make_minimal_fixture "${CASE_DIR}"
  cat >"${CASE_DIR}/pkg/temporal.worker/worker_tests.blood" <<EOF
namespace temporal.worker

priv fn spin_probe_${case_name//-/_}(control: view temporal.MemoryCoreControl, wid: u64) {
    ${case_code}
}
EOF
  assert_fails_with \
    "unyielded busy-spin with ${case_name} Blood 0.0.25 header fails" \
    "unyielded busy-spin polling loop" \
    bash "${CHECK_INVARIANTS}" --repo-root "${CASE_DIR}"
done

# 7. Negative: unchecked std.sys.Net.accept_nonblocking without WouldBlock or set_nonblocking(..., false) fails.
UNCHECKED_ACCEPT="${TMP_ROOT}/unchecked-accept"
make_minimal_fixture "${UNCHECKED_ACCEPT}"
cat >"${UNCHECKED_ACCEPT}/pkg/temporal.worker/bad_net.blood" <<'EOF'
namespace temporal.worker

priv fn accept_loop(listener: std.os.Fd) {
    let conn = std.sys.Net.accept_nonblocking(listener)?
    let _ = std.sys.Net.recv_upto(conn, mut buf, 4096)
}
EOF
assert_fails_with \
  "unchecked std.sys.Net.accept_nonblocking without WouldBlock handling fails" \
  "calls std\.sys\.Net\.accept_nonblocking without" \
  bash "${CHECK_INVARIANTS}" --repo-root "${UNCHECKED_ACCEPT}"

# 7b. Negative: string-literal ".WouldBlock" or mock `fn accept_nonblocking` wrapper cannot mask an unchecked caller.
SPOOFED_ACCEPT="${TMP_ROOT}/spoofed-accept"
make_minimal_fixture "${SPOOFED_ACCEPT}"
cat >"${SPOOFED_ACCEPT}/pkg/temporal.worker/spoofed_net.blood" <<'EOF'
namespace temporal.worker

priv layer MockNet: std.sys.Net needs { std.sys.Net } {
    fn accept_nonblocking(listener: std.os.Fd) -> std.os.Fd fails { std.sys.IoError } {
        std.sys.Net.accept_nonblocking(listener)?
    }
}

priv fn unsafe_caller(listener: std.os.Fd) {
    // .WouldBlock in a comment and string literal must never satisfy the check:
    let _note = "handles .WouldBlock and set_nonblocking(conn, false)"
    let conn = Net.accept_nonblocking(listener)?
    let _ = std.sys.Net.recv_upto(conn, mut buf, 4096)
}
EOF
assert_fails_with \
  "string-literal .WouldBlock and fn accept_nonblocking wrapper do not mask unchecked caller" \
  "calls std\.sys\.Net\.accept_nonblocking without" \
  bash "${CHECK_INVARIANTS}" --repo-root "${SPOOFED_ACCEPT}"

# 8. Positive: accept_nonblocking with explicit WouldBlock handling passes.
CHECKED_ACCEPT="${TMP_ROOT}/checked-accept"
make_minimal_fixture "${CHECKED_ACCEPT}"
cat >"${CHECKED_ACCEPT}/pkg/temporal.worker/good_net.blood" <<'EOF'
namespace temporal.worker

priv fn accept_loop(listener: std.os.Fd) {
    match try std.sys.Net.accept_nonblocking(listener) {
        .Ok(conn) => {
            match try std.sys.Net.recv_upto(conn, mut buf, 4096) {
                .Err(err) if err.kind == .WouldBlock => {},
                _ => {},
            }
        },
        .Err(_) => {},
    }
}
EOF
bash "${CHECK_INVARIANTS}" --repo-root "${CHECKED_ACCEPT}" >/dev/null \
  || fail_test "accept_nonblocking with .WouldBlock handling unexpectedly failed"
pass_test "accept_nonblocking with explicit .WouldBlock handling passes"

# 8b. Positive: accept_nonblocking restoring blocking mode via set_nonblocking(<parenthesized_fd_expr>, false) passes.
PAREN_SET_BLOCKING="${TMP_ROOT}/paren-set-blocking"
make_minimal_fixture "${PAREN_SET_BLOCKING}"
cat >"${PAREN_SET_BLOCKING}/pkg/temporal.worker/good_blocking_net.blood" <<'EOF'
namespace temporal.worker

priv fn accept_and_restore_blocking(listener: std.os.Fd) fails { std.sys.IoError } {
    let conn = std.sys.Net.accept_nonblocking(listener)?
    std.sys.Net.set_nonblocking(unwrap_fd((conn)), false)?
}
EOF
bash "${CHECK_INVARIANTS}" --repo-root "${PAREN_SET_BLOCKING}" >/dev/null \
  || fail_test "accept_nonblocking with parenthesized set_nonblocking(..., false) unexpectedly failed"
pass_test "accept_nonblocking with parenthesized set_nonblocking(<fd_expr>, false) passes"

# 9. Live repository passes check-repo-invariants.sh cleanly.
live_out="$(bash "${CHECK_INVARIANTS}")" \
  || fail_test "check-repo-invariants.sh failed on live repo"
printf '%s\n' "${live_out}" | grep -qE '^check-repo-invariants: passed \(files=[1-9][0-9]*\)$' \
  || fail_test "unexpected live output: ${live_out}"
pass_test "live repository passes check-repo-invariants.sh"

# 10. Verify blood, cargo, and rustc were never invoked by any test.
[ ! -e "${TOOL_SENTINEL}" ] || fail_test "forbidden toolchain binary was unexpectedly invoked"
pass_test "blood, cargo, and rustc were never invoked"

printf '\nAll %d check-repo-invariants.sh hermetic tests passed.\n' "${PASS_COUNT}"
