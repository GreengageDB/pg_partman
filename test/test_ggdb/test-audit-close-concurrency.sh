#!/usr/bin/env bash

set -u

PSQL=${PSQL:-psql}
DATABASE=${PGDATABASE:-postgres}
TIMEOUT=${AUDIT_TEST_TIMEOUT:-30}
psql_command=("$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE")
test_id="partman_close_audit_concurrent_$$_$(date +%s)"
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

if ! query "SELECT partman.partman_add_audit_step(audit_id, '$test_id:step_' || audit_id)
    FROM (VALUES ($held_audit), ($independent_1), ($independent_2), ($independent_3)) AS a(audit_id)" >/dev/null; then
    printf 'Bail out! Could not create test audit steps\n'
    exit 1
fi

# Keep one caller transaction open after its local close. Other sessions must
# still close their independent audits within the per-call timeout.
timeout "$TIMEOUT" "${psql_command[@]}" >"$work_dir/held" 2>"$work_dir/held.error" <<SQL &
BEGIN;
SELECT partman.partman_close_audit($held_audit);
SELECT pg_sleep(2);
ROLLBACK;
SQL
held_pid=$!
sleep 0.2

labels=(independent_1 independent_2 independent_3)
declare -A pids
declare -A statuses
for label in "${labels[@]}"; do
    timeout "$TIMEOUT" "${psql_command[@]}" \
        -c "SELECT partman.partman_close_audit(${!label})" \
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
ok "$independent_valid" 'Concurrent independent audits: all closes completed while another caller transaction remained open'

independent_final=$(query "SELECT count(*) = 3 FROM partman.partman_audit
    WHERE audit_id IN ($independent_1, $independent_2, $independent_3)
        AND status = 'OK' AND end_time IS NOT NULL")
ok_result "$independent_final" 'Concurrent independent audits: every committed status and timestamp is visible'

held_status=0
wait "$held_pid" || held_status=$?
ok "$held_status" 'Open caller: close and subsequent rollback completed without blocking'

held_final=$(query "SELECT status = 'RUNNING' AND end_time IS NULL
    FROM partman.partman_audit WHERE audit_id = $held_audit")
ok_result "$held_final" 'Open caller: local close rolls back with the caller'

timestamps=$(query "SELECT count(*) = 3 FROM partman.partman_audit
    WHERE audit_id IN ($audits) AND status = 'OK' AND end_time >= audit_time")
ok_result "$timestamps" 'Concurrent execution: all three committed audits have coherent final values'

steps=$(query "SELECT count(*) = 4 FROM partman.partman_audit_step
    WHERE audit_id IN ($audits) AND status = 'PENDING'
        AND message = '$test_id:step_' || audit_id AND step_time IS NOT NULL")
ok_result "$steps" 'Concurrent execution: associated steps remain unchanged'

record_count=$(query "SELECT count(*) = 4 FROM partman.partman_audit WHERE audit_id IN ($audits)")
ok_result "$record_count" 'Concurrent execution: no audit records were lost or added'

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
