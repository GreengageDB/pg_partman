#!/usr/bin/env bash

set -u

PSQL=${PSQL:-psql}
DATABASE=${PGDATABASE:-postgres}
psql_command=("$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE")
test_id="partman_fail_audit_exception_$$_$(date +%s)"
schema="$test_id"
parent_table="$schema.failing_id"
audit_id=
step_id=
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

run_warning() {
    local description=$1
    local expected=$2
    local sql=$3
    local output
    local status
    output=$("${psql_command[@]}" -c "SET standard_conforming_strings = on; $sql" 2>&1)
    status=$?
    if [[ $status -eq 0 && $output == "WARNING:  $expected" ]]; then
        ok 0 "$description"
    else
        printf '# status=%s output=%s\n' "$status" "$output" >&2
        ok 1 "$description"
    fi
}

run_warning_contains() {
    local description=$1
    local expected=$2
    local sql=$3
    local output
    local status
    output=$("${psql_command[@]}" -c "$sql" 2>&1)
    status=$?
    if [[ $status -eq 0 && $output == *"WARNING:  $expected"* ]]; then
        ok 0 "$description"
    else
        printf '# status=%s output=%s\n' "$status" "$output" >&2
        ok 1 "$description"
    fi
}

cleanup() {
    query "DELETE FROM partman.part_config WHERE parent_table = '$parent_table';
        DROP SCHEMA IF EXISTS $schema CASCADE;
        DELETE FROM partman.partman_audit_step WHERE audit_id IN (
            SELECT audit_id FROM partman.partman_audit WHERE part_table = '$parent_table');
        DELETE FROM partman.partman_audit WHERE part_table = '$parent_table';" >/dev/null 2>&1 || true
    if [[ -n $audit_id ]]; then
        query "DELETE FROM partman.partman_audit_step WHERE step_id = $step_id;
            DELETE FROM partman.partman_audit WHERE audit_id = $audit_id;" >/dev/null 2>&1 || true
    fi
}

trap cleanup EXIT

if ! command -v "$PSQL" >/dev/null 2>&1; then
    printf 'Bail out! psql executable not found: %s\n' "$PSQL"
    exit 1
fi

audit_id=$(query "SELECT partman.partman_add_audit('$test_id:direct')") || {
    printf 'Bail out! Could not create the direct exception-mode audit\n'
    exit 1
}
step_id=$(query "SELECT partman.partman_add_audit_step($audit_id, '$test_id:direct_before')") || {
    printf 'Bail out! Could not create the direct exception-mode audit step\n'
    exit 1
}

run_warning 'Explicit exception mode emits only the supplied warning' \
    'Exception failure' \
    "SELECT partman.partman_fail_audit($audit_id, $step_id, 'Exception failure', true);"
run_warning 'Exception before audit initialization warns with NULL identifiers' \
    'Failure before audit initialization' \
    "SELECT partman.partman_fail_audit(NULL, NULL, 'Failure before audit initialization', true);"
run_warning 'Invalid identifiers are not validated in exception mode' \
    'Invalid identifiers' \
    "SELECT partman.partman_fail_audit(-1, -2, 'Invalid identifiers', true);"
run_warning 'Exception mode does not attempt the unavailable audit connection' \
    'Connection-independent failure' \
    "SET pg_partman.audit_conninfo = 'host=/tmp port=1 connect_timeout=1';
     SELECT partman.partman_fail_audit($audit_id, $step_id, 'Connection-independent failure', true);"

messages=(
    'percent signs|100% %s %'
    "single quotes|single ' quote"
    'backslashes|back\slash'
    $'newlines|line one\nline two'
    'Unicode|Unicode Привет 世界'
    'SQL errors|SQL ERROR: division by zero'
)
for entry in "${messages[@]}"; do
    label=${entry%%|*}
    message=${entry#*|}
    sql_message=${message//\'/\'\'}
    run_warning "Diagnostic message preserves $label" "$message" \
        "SELECT partman.partman_fail_audit(NULL, NULL, '$sql_message', true);"
done

handler_sql="DO \$\$
BEGIN
    BEGIN
        BEGIN
            PERFORM 1 / 0;
        EXCEPTION WHEN OTHERS THEN
            PERFORM partman.partman_fail_audit($audit_id, $step_id,
                'ERROR: ' || SQLERRM, p_from_exception => true);
            RAISE;
        END;
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;
END
\$\$;"
run_warning 'Real exception handler warns with the original diagnostic' \
    'ERROR: division by zero' "$handler_sql"

uncaught_sql="DO \$\$
BEGIN
    BEGIN
        PERFORM 1 / 0;
    EXCEPTION WHEN OTHERS THEN
        PERFORM partman.partman_fail_audit($audit_id, $step_id,
            'ERROR: ' || SQLERRM, p_from_exception => true);
        RAISE;
    END;
END
\$\$;"
uncaught_output=$("${psql_command[@]}" -c '\set VERBOSITY verbose' -c "$uncaught_sql" 2>&1)
uncaught_status=$?
if [[ $uncaught_status -ne 0 && $uncaught_output == *'WARNING:  01000: ERROR: division by zero'* \
    && $uncaught_output == *'ERROR:  22012: division by zero'* ]]; then
    ok 0 'Rethrown exception preserves warning, propagation, and SQLSTATE 22012'
else
    printf '# status=%s output=%s\n' "$uncaught_status" "$uncaught_output" >&2
    ok 1 'Rethrown exception preserves warning, propagation, and SQLSTATE 22012'
fi

query "CREATE SCHEMA $schema;
    CREATE TABLE $parent_table (id bigint NOT NULL)
        DISTRIBUTED BY (id) PARTITION BY RANGE (id);
    SELECT partman.create_partition('$parent_table', 'id', '100',
        p_start_partition => '0', p_premake => 1, p_jobmon => false);
    UPDATE partman.part_config SET jobmon = true WHERE parent_table = '$parent_table';" >/dev/null || {
    printf 'Bail out! Could not create the integration fixture\n'
    exit 1
}
run_warning_contains 'Exception-based caller integration emits the original diagnostic warning' \
    'ERROR: ' \
    "DO \$\$
     BEGIN
         BEGIN
             PERFORM partman.create_partition_id('$parent_table', NULL::bigint[]);
         EXCEPTION WHEN OTHERS THEN
             NULL;
         END;
     END
     \$\$;"
integration_unchanged=$(query "SELECT count(*) = 1
    FROM partman.partman_audit a
    JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id
    WHERE a.part_table = '$parent_table' AND a.status = 'RUNNING' AND a.end_time IS NULL
        AND s.status = 'PENDING' AND s.message = 'EXCEPTION before first step logged'")
ok_result "$integration_unchanged" 'Exception-based caller integration leaves audit records unchanged'

cleanup
remaining=$(query "SELECT
    (SELECT count(*) FROM partman.partman_audit WHERE audit_id = $audit_id OR part_table = '$parent_table') +
    (SELECT count(*) FROM partman.partman_audit_step WHERE step_id = $step_id OR audit_id IN (
        SELECT audit_id FROM partman.partman_audit WHERE part_table = '$parent_table'))")
if [[ $remaining == 0 ]]; then
    ok 0 'Cleanup removes all warning-test audit records and fixtures'
else
    ok 1 'Cleanup removes all warning-test audit records and fixtures'
fi

printf '1..%d\n' "$test_number"
trap - EXIT

if [[ $failures -ne 0 ]]; then
    exit 1
fi
