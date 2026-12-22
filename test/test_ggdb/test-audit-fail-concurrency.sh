#!/usr/bin/env bash

set -u

PSQL=${PSQL:-psql}
DATABASE=${PGDATABASE:-postgres}
TIMEOUT=${AUDIT_TEST_TIMEOUT:-30}
psql_command=("$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE")
test_id="partman_fail_audit_concurrent_$$_$(date +%s)"
work_dir=$(mktemp -d)
audits=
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

if ! created=$(query "SELECT
    partman.partman_add_audit('$test_id:held') || '|' ||
    partman.partman_add_audit('$test_id:independent_1') || '|' ||
    partman.partman_add_audit('$test_id:independent_2') || '|' ||
    partman.partman_add_audit('$test_id:independent_3')"); then
    printf 'Bail out! Could not create test audits\n'
    exit 1
fi
IFS='|' read -r held_audit independent_1 independent_2 independent_3 <<< "$created"
audits="$held_audit,$independent_1,$independent_2,$independent_3"

if ! created_steps=$(query "SELECT
    partman.partman_add_audit_step($held_audit, '$test_id:held_before') || '|' ||
    partman.partman_add_audit_step($independent_1, '$test_id:independent_1_before') || '|' ||
    partman.partman_add_audit_step($independent_2, '$test_id:independent_2_before') || '|' ||
    partman.partman_add_audit_step($independent_3, '$test_id:independent_3_before')"); then
    printf 'Bail out! Could not create test audit steps\n'
    exit 1
fi
IFS='|' read -r held_step independent_step_1 independent_step_2 independent_step_3 <<< "$created_steps"

# Keep one caller transaction open after its autonomous failure. Other sessions must
# still fail their independent audits within the per-call timeout.
timeout "$TIMEOUT" "${psql_command[@]}" >"$work_dir/held" 2>"$work_dir/held.error" <<SQL &
BEGIN;
SELECT partman.partman_fail_audit($held_audit, $held_step, '$test_id:held_diagnostic');
SELECT pg_sleep(2);
ROLLBACK;
SQL
held_pid=$!
sleep 0.2

labels=(independent_1 independent_2 independent_3)
declare -A pids
declare -A statuses
for label in "${labels[@]}"; do
    audit_variable=$label
    step_variable=${label/independent_/independent_step_}
    timeout "$TIMEOUT" "${psql_command[@]}" \
        -c "SELECT partman.partman_fail_audit(${!audit_variable}, ${!step_variable}, '$test_id:${label}_diagnostic')" \
        >"$work_dir/$label" 2>"$work_dir/$label.error" &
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
ok "$independent_valid" 'Concurrent independent audits: all failures completed while another caller transaction remained open'

independent_final=$(query "SELECT count(*) = 3 FROM partman.partman_audit
    WHERE audit_id IN ($independent_1, $independent_2, $independent_3)
        AND status = 'FAILED' AND end_time IS NOT NULL")
ok_result "$independent_final" 'Concurrent independent audits: every autonomous status and timestamp is visible'

held_status=0
wait "$held_pid" || held_status=$?
ok "$held_status" 'Open caller: failure logging and subsequent rollback completed without blocking'

held_final=$(query "SELECT status = 'FAILED' AND end_time IS NOT NULL
    FROM partman.partman_audit WHERE audit_id = $held_audit")
ok_result "$held_final" 'Open caller: autonomous failure survives rollback'

steps=$(query "SELECT count(*) = 4 FROM partman.partman_audit_step s
    JOIN (VALUES
        ($held_step, $held_audit, '$test_id:held_diagnostic'),
        ($independent_step_1, $independent_1, '$test_id:independent_1_diagnostic'),
        ($independent_step_2, $independent_2, '$test_id:independent_2_diagnostic'),
        ($independent_step_3, $independent_3, '$test_id:independent_3_diagnostic')
    ) AS expected (step_id, audit_id, message) ON expected.step_id = s.step_id
    WHERE s.audit_id = expected.audit_id AND s.status = 'CRITICAL'
        AND s.message = expected.message AND s.step_time IS NOT NULL")
ok_result "$steps" 'Concurrent execution: every diagnostic remains associated with its own audit and step'

coherent=$(query "SELECT count(*) = 4 FROM partman.partman_audit a
    JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id
    WHERE a.audit_id IN ($audits) AND a.status = 'FAILED' AND a.end_time >= a.audit_time
        AND s.status = 'CRITICAL' AND s.step_time IS NOT NULL")
ok_result "$coherent" 'Concurrent execution: all parent and step updates are complete and coherent'

record_count=$(query "SELECT
    (SELECT count(*) FROM partman.partman_audit WHERE audit_id IN ($audits)) = 4 AND
    (SELECT count(*) FROM partman.partman_audit_step WHERE audit_id IN ($audits)) = 4")
ok_result "$record_count" 'Concurrent execution: no audit or step records were lost or added'

cleanup_records
remaining=$(query "SELECT
    (SELECT count(*) FROM partman.partman_audit WHERE audit_id IN ($audits)) +
    (SELECT count(*) FROM partman.partman_audit_step WHERE audit_id IN ($audits))")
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
