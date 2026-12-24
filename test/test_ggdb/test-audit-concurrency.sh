#!/usr/bin/env bash

# Independent psql sessions exercise Greengage audit locking and row consistency.
set -u

PSQL=${PSQL:-psql}
DATABASE=${PGDATABASE:-postgres}
TIMEOUT=${AUDIT_TEST_TIMEOUT:-30}
psql_command=("$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE")
test_id="partman_audit_concurrent_$$_$(date +%s)"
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

cleanup() {
    if [[ -n $audit_a && -n $audit_b ]]; then
        query "DELETE FROM partman.partman_audit_step WHERE audit_id IN ($audit_a, $audit_b);
            DELETE FROM partman.partman_audit WHERE audit_id IN ($audit_a, $audit_b);" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$work_dir"
}
trap cleanup EXIT

if ! command -v "$PSQL" >/dev/null 2>&1; then
    printf 'Bail out! psql executable not found: %s\n' "$PSQL"
    exit 1
fi
if ! command -v timeout >/dev/null 2>&1; then
    printf 'Bail out! timeout executable is required\n'
    exit 1
fi

if ! created=$(query "SELECT
    partman.partman_add_audit('$test_id:a') || '|' ||
    partman.partman_add_audit('$test_id:b')"); then
    printf 'Bail out! Could not create parent audits\n'
    exit 1
fi
IFS='|' read -r audit_a audit_b <<< "$created"
if ! steps=$(query "SELECT
    partman.partman_add_audit_step($audit_a, '$test_id:held_before') || '|' ||
    partman.partman_add_audit_step($audit_b, '$test_id:independent_before') || '|' ||
    partman.partman_add_audit_step($audit_b, '$test_id:update_before')"); then
    printf 'Bail out! Could not create audit steps\n'
    exit 1
fi
IFS='|' read -r held_step independent_step update_step <<< "$steps"

# Concurrent inserts include one shared parent and one independent parent.
labels=(same_1 same_2 same_3 other)
declare -A pids statuses step_ids
for label in "${labels[@]}"; do
    parent=$audit_a
    [[ $label == other ]] && parent=$audit_b
    timeout "$TIMEOUT" "${psql_command[@]}" \
        -c "SELECT partman.partman_add_audit_step($parent, '$test_id:$label')" \
        >"$work_dir/$label" 2>"$work_dir/$label.error" &
    pids[$label]=$!
done
add_status=0
for label in "${labels[@]}"; do
    statuses[$label]=0
    wait "${pids[$label]}" || statuses[$label]=$?
    [[ ${statuses[$label]} -eq 0 ]] || add_status=1
    IFS= read -r step_ids[$label] <"$work_dir/$label" || step_ids[$label]=0
done
ok "$add_status" 'Concurrent step creation completes for shared and independent parents'
parents_ok=$(query "SELECT count(*) = 4 AND count(DISTINCT s.step_id) = 4
    FROM partman.partman_audit_step s
    JOIN (VALUES
        (${step_ids[same_1]:-0}, $audit_a, '$test_id:same_1'),
        (${step_ids[same_2]:-0}, $audit_a, '$test_id:same_2'),
        (${step_ids[same_3]:-0}, $audit_a, '$test_id:same_3'),
        (${step_ids[other]:-0}, $audit_b, '$test_id:other')
    ) expected(step_id, audit_id, message) USING (step_id)
    WHERE s.audit_id = expected.audit_id AND s.message = expected.message")
ok_result "$parents_ok" 'Concurrent steps retain unique IDs, messages, and parent associations'

# Updates of one row serialize without mixing status and message from calls.
update_status=(OK CRITICAL)
for i in 0 1; do
    timeout "$TIMEOUT" "${psql_command[@]}" \
        -c "SELECT partman.partman_update_audit_step($update_step, '${update_status[$i]}', '$test_id:update_$i')" \
        >"$work_dir/update_$i" 2>"$work_dir/update_$i.error" &
    pids[update_$i]=$!
done
updates_ok=0
for i in 0 1; do
    wait "${pids[update_$i]}" || updates_ok=1
done
ok "$updates_ok" 'Concurrent updates of one step both complete'
coherent=$(query "SELECT count(*) = 1 FROM partman.partman_audit_step s
    JOIN (VALUES ('OK', '$test_id:update_0'), ('CRITICAL', '$test_id:update_1'))
        expected(status, message) USING (status, message)
    WHERE s.step_id = $update_step AND s.audit_id = $audit_b")
ok_result "$coherent" 'Concurrent update leaves one coherent parent-linked step'

# A held parent/step failure must not block an independent audit. The held
# transaction then rolls back both rows together.
timeout "$TIMEOUT" "${psql_command[@]}" >"$work_dir/held" 2>"$work_dir/held.error" <<SQL &
BEGIN;
SELECT partman.partman_fail_audit($audit_a, $held_step, '$test_id:held_failure');
SELECT pg_sleep(2);
ROLLBACK;
SQL
held_pid=$!
sleep 0.2
timeout "$TIMEOUT" "${psql_command[@]}" \
    -c "SELECT partman.partman_fail_audit($audit_b, $independent_step, '$test_id:independent_failure')" \
    >"$work_dir/independent" 2>"$work_dir/independent.error"
independent_status=$?
ok "$independent_status" 'Independent audit failure completes while another parent is locked'
independent_ok=$(query "SELECT a.status = 'FAILED' AND a.end_time IS NOT NULL
        AND s.status = 'CRITICAL' AND s.message = '$test_id:independent_failure'
    FROM partman.partman_audit a
    JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id AND s.step_id = $independent_step
    WHERE a.audit_id = $audit_b")
ok_result "$independent_ok" 'Independent committed parent and step failure stay consistent'
held_status=0
wait "$held_pid" || held_status=$?
ok "$held_status" 'Held failure transaction completes without unexpected blocking'
held_ok=$(query "SELECT a.status = 'RUNNING' AND a.end_time IS NULL
        AND s.status = 'PENDING' AND s.message = '$test_id:held_before'
    FROM partman.partman_audit a
    JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id AND s.step_id = $held_step
    WHERE a.audit_id = $audit_a")
ok_result "$held_ok" 'Rollback restores the held parent and step together'

cleanup
trap - EXIT
remaining=$(query "SELECT NOT EXISTS (SELECT 1 FROM partman.partman_audit WHERE audit_id IN ($audit_a, $audit_b))
    AND NOT EXISTS (SELECT 1 FROM partman.partman_audit_step WHERE audit_id IN ($audit_a, $audit_b))")
ok_result "$remaining" 'Cleanup removes all concurrency audit records'
printf '1..%d\n' "$test_number"
if [[ $failures -ne 0 ]]; then
    exit 1
fi
