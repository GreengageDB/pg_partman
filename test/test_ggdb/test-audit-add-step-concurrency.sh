#!/usr/bin/env bash

set -u

PSQL=${PSQL:-psql}
DATABASE=${PGDATABASE:-postgres}
TIMEOUT=${AUDIT_TEST_TIMEOUT:-30}
psql_command=("$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE")
test_id="partman_add_audit_step_concurrent_$$_$(date +%s)"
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

labels=(diff_a diff_b same_1 same_2 same_3 same_4)
declare -A pids
declare -A steps
declare -A statuses

for label in "${labels[@]}"; do
    audit_id=$audit_a
    if [[ $label == diff_b ]]; then
        audit_id=$audit_b
    fi
    timeout "$TIMEOUT" "${psql_command[@]}" \
        -c "SELECT partman.partman_add_audit_step($audit_id, '$test_id:$label')" \
        > "$work_dir/$label" &
    pids[$label]=$!
done

for label in "${labels[@]}"; do
    statuses[$label]=0
    wait "${pids[$label]}" || statuses[$label]=$?
    steps[$label]=
    if [[ -f $work_dir/$label ]]; then
        IFS= read -r steps[$label] < "$work_dir/$label" || true
    fi
done

valid_diff=0
for label in diff_a diff_b; do
    if [[ ${statuses[$label]} -ne 0 || ! ${steps[$label]} =~ ^[0-9]+$ ]]; then
        valid_diff=1
    fi
done
ok "$valid_diff" 'Concurrent different audits: both calls returned IDs without blocking'

unique_diff=0
if [[ ${steps[diff_a]} == "${steps[diff_b]}" || $valid_diff -ne 0 ]]; then
    unique_diff=1
fi
ok "$unique_diff" 'Concurrent different audits: identifiers are unique'

diff_parents=$(query "SELECT count(*) = 2 FROM partman.partman_audit_step
    WHERE (step_id = ${steps[diff_a]:-0} AND audit_id = $audit_a)
        OR (step_id = ${steps[diff_b]:-0} AND audit_id = $audit_b)")
ok_result "$diff_parents" 'Concurrent different audits: parent associations are correct'

valid_same=0
for label in same_1 same_2 same_3 same_4; do
    if [[ ${statuses[$label]} -ne 0 || ! ${steps[$label]} =~ ^[0-9]+$ ]]; then
        valid_same=1
    fi
done
ok "$valid_same" 'Concurrent same audit: no calls were lost or unexpectedly blocked'

unique_same=0
if [[ $valid_same -ne 0 ]]; then
    unique_same=1
else
    declare -A seen=()
    for label in same_1 same_2 same_3 same_4; do
        if [[ -n ${seen[${steps[$label]}]:-} ]]; then
            unique_same=1
        fi
        seen[${steps[$label]}]=1
    done
    if [[ ${#seen[@]} -ne 4 ]]; then
        unique_same=1
    fi
fi
ok "$unique_same" 'Concurrent same audit: identifiers are unique'

same_parents=$(query "SELECT count(*) = 4 FROM partman.partman_audit_step
    WHERE audit_id = $audit_a AND step_id IN
        (${steps[same_1]:-0}, ${steps[same_2]:-0}, ${steps[same_3]:-0}, ${steps[same_4]:-0})")
ok_result "$same_parents" 'Concurrent same audit: every step has the shared parent'

messages=$(query "SELECT count(*) = 6
    FROM partman.partman_audit_step s
    JOIN (VALUES
        (${steps[diff_a]:-0}, '$test_id:diff_a'),
        (${steps[diff_b]:-0}, '$test_id:diff_b'),
        (${steps[same_1]:-0}, '$test_id:same_1'),
        (${steps[same_2]:-0}, '$test_id:same_2'),
        (${steps[same_3]:-0}, '$test_id:same_3'),
        (${steps[same_4]:-0}, '$test_id:same_4')
    ) AS expected (step_id, message) ON expected.step_id = s.step_id
    WHERE s.message = expected.message")
ok_result "$messages" 'Concurrent execution: all messages and records preserved'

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
