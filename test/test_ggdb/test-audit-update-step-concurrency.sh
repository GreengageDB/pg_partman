#!/usr/bin/env bash

set -u

PSQL=${PSQL:-psql}
DATABASE=${PGDATABASE:-postgres}
TIMEOUT=${AUDIT_TEST_TIMEOUT:-30}
psql_command=("$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE")
test_id="partman_update_audit_step_concurrent_$$_$(date +%s)"
work_dir=$(mktemp -d)
audit_a=
audit_b=
test_number=0
failures=0

query() {
    "${psql_command[@]}" -c "$1"
}

ok() {
    local status=$1
    local description=$2
    test_number=$((test_number + 1))
    if [[ $status -eq 0 ]]; then
        printf 'ok %d - %s\n' "$test_number" "$description"
    else
        printf 'not ok %d - %s\n' "$test_number" "$description"
        failures=$((failures + 1))
    fi
}

ok_result() {
    if [[ $1 == t ]]; then
        ok 0 "$2"
    else
        ok 1 "$2"
    fi
}

cleanup_records() {
    local audits=$audit_a
    if [[ -n $audit_b ]]; then
        audits="$audits,$audit_b"
    fi
    if [[ -n $audits ]]; then
        query "DELETE FROM partman.partman_audit_step WHERE audit_id IN ($audits);
            DELETE FROM partman.partman_audit WHERE audit_id IN ($audits);" >/dev/null || true
    fi
}

cleanup_all() {
    cleanup_records
    rm -rf -- "$work_dir"
}

trap cleanup_all EXIT

if ! command -v "$PSQL" >/dev/null 2>&1; then
    printf 'Bail out! psql executable not found: %s\n' "$PSQL"
    exit 1
fi
if ! command -v timeout >/dev/null 2>&1; then
    printf 'Bail out! timeout executable is required\n'
    exit 1
fi

if ! parents=$(query "SELECT partman.partman_add_audit('$test_id:parent_a') || '|' ||
    partman.partman_add_audit('$test_id:parent_b')"); then
    printf 'Bail out! Could not create test parent audits\n'
    exit 1
fi
IFS='|' read -r audit_a audit_b <<< "$parents"

if ! created_steps=$(query "SELECT
    partman.partman_add_audit_step($audit_a, '$test_id:same_a1_before') || '|' ||
    partman.partman_add_audit_step($audit_a, '$test_id:same_a2_before') || '|' ||
    partman.partman_add_audit_step($audit_b, '$test_id:diff_b_before') || '|' ||
    partman.partman_add_audit_step($audit_a, '$test_id:sentinel_before') || '|' ||
    partman.partman_add_audit_step($audit_b, '$test_id:same_step_before')"); then
    printf 'Bail out! Could not create test audit steps\n'
    exit 1
fi
IFS='|' read -r same_a1 same_a2 diff_b sentinel same_step <<< "$created_steps"
sentinel_time=$(query "SELECT step_time FROM partman.partman_audit_step WHERE step_id = $sentinel")

labels=(same_a1 same_a2 diff_b)
declare -A pids
declare -A statuses
declare -A expected_status=([same_a1]=OK [same_a2]=NOTICE [diff_b]=WARNING)

for label in "${labels[@]}"; do
    timeout "$TIMEOUT" "${psql_command[@]}" \
        -c "SELECT partman.partman_update_audit_step(${!label}, '${expected_status[$label]}', '$test_id:${label}_after')" \
        > "$work_dir/$label" 2> "$work_dir/$label.error" &
    pids[$label]=$!
done

independent_valid=0
for label in "${labels[@]}"; do
    statuses[$label]=0
    wait "${pids[$label]}" || statuses[$label]=$?
    if [[ ${statuses[$label]} -ne 0 ]]; then
        independent_valid=1
    fi
done
ok "$independent_valid" 'Concurrent independent steps: all updates completed without unexpected blocking'

same_audit=$(query "SELECT count(*) = 2 FROM partman.partman_audit_step s
    JOIN (VALUES
        ($same_a1, 'OK', '$test_id:same_a1_after'),
        ($same_a2, 'NOTICE', '$test_id:same_a2_after')
    ) AS expected (step_id, status, message) ON expected.step_id = s.step_id
    WHERE s.audit_id = $audit_a AND s.status = expected.status AND s.message = expected.message")
ok_result "$same_audit" 'Concurrent same audit: both independent step updates are preserved'

different_audit=$(query "SELECT status = 'WARNING' AND message = '$test_id:diff_b_after'
    FROM partman.partman_audit_step WHERE step_id = $diff_b AND audit_id = $audit_b")
ok_result "$different_audit" 'Concurrent different audits: independent step update is preserved'

parents_unchanged=$(query "SELECT count(*) = 2 FROM partman.partman_audit
    WHERE (audit_id = $audit_a AND message = '$test_id:parent_a')
        OR (audit_id = $audit_b AND message = '$test_id:parent_b')
    GROUP BY () HAVING count(*) FILTER (WHERE status = 'RUNNING' AND end_time IS NULL) = 2")
ok_result "$parents_unchanged" 'Concurrent independent steps: parent audits remain unchanged'

sentinel_unchanged=$(query "SELECT status = 'PENDING' AND message = '$test_id:sentinel_before'
    AND step_time = '$sentinel_time'::timestamptz AND audit_id = $audit_a
    FROM partman.partman_audit_step WHERE step_id = $sentinel")
ok_result "$sentinel_unchanged" 'Concurrent independent steps: unrelated step remains completely unchanged'

same_labels=(same_1 same_2 same_3 same_4)
declare -A same_status=([same_1]=OK [same_2]=NOTICE [same_3]=WARNING [same_4]=CRITICAL)
for label in "${same_labels[@]}"; do
    timeout "$TIMEOUT" "${psql_command[@]}" \
        -c "SELECT partman.partman_update_audit_step($same_step, '${same_status[$label]}', '$test_id:${label}_after')" \
        > "$work_dir/$label" 2> "$work_dir/$label.error" &
    pids[$label]=$!
done

same_valid=0
for label in "${same_labels[@]}"; do
    statuses[$label]=0
    wait "${pids[$label]}" || statuses[$label]=$?
    if [[ ${statuses[$label]} -ne 0 ]]; then
        same_valid=1
    fi
done
ok "$same_valid" 'Concurrent same step: all serialized updates completed'

coherent_final=$(query "SELECT count(*) = 1 FROM partman.partman_audit_step s
    JOIN (VALUES
        ('OK', '$test_id:same_1_after'),
        ('NOTICE', '$test_id:same_2_after'),
        ('WARNING', '$test_id:same_3_after'),
        ('CRITICAL', '$test_id:same_4_after')
    ) AS expected (status, message) ON expected.status = s.status
    WHERE s.step_id = $same_step AND s.message = expected.message")
ok_result "$coherent_final" 'Concurrent same step: final status and message come from one complete update'

same_identity=$(query "SELECT count(*) = 1 FROM partman.partman_audit_step
    WHERE step_id = $same_step AND audit_id = $audit_b AND step_time IS NOT NULL")
ok_result "$same_identity" 'Concurrent same step: one record retains its identity, parent and timestamp'

independent_remain=$(query "SELECT count(*) = 3 FROM partman.partman_audit_step s
    JOIN (VALUES
        ($same_a1, 'OK', '$test_id:same_a1_after'),
        ($same_a2, 'NOTICE', '$test_id:same_a2_after'),
        ($diff_b, 'WARNING', '$test_id:diff_b_after')
    ) AS expected (step_id, status, message) ON expected.step_id = s.step_id
    WHERE s.status = expected.status AND s.message = expected.message")
ok_result "$independent_remain" 'Concurrent same step: unrelated updates remain preserved'

cleanup_records
remaining=$(query "SELECT
    (SELECT count(*) FROM partman.partman_audit WHERE audit_id IN ($audit_a, $audit_b)) +
    (SELECT count(*) FROM partman.partman_audit_step WHERE audit_id IN ($audit_a, $audit_b))")
if [[ $remaining == 0 ]]; then
    ok 0 'Cleanup: only test-created audit and step IDs were removed'
else
    ok 1 'Cleanup: only test-created audit and step IDs were removed'
fi

printf '1..%d\n' "$test_number"
trap - EXIT
rm -rf -- "$work_dir"

if [[ $failures -ne 0 ]]; then
    exit 1
fi
