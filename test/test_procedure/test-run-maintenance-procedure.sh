#!/usr/bin/env bash

# Run in a fresh database with pg_partman in partman and without dblink.
# Procedures commit, and this test explicitly removes every object and audit it creates.

set -u

PSQL=${PSQL:-psql}
DATABASE=${PGDATABASE:-postgres}
psql_command=("$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE")
test_id="partman_maintenance_proc_$$_$(date +%s)"
schema="$test_id"
test_number=0
failures=0
concurrent_pid=
tmpdir=
tracked_audit_ids=

query() {
    "${psql_command[@]}" -c "$1"
}

run_session() {
    "$PSQL" -X -qAt -v ON_ERROR_STOP=0 -v VERBOSITY=verbose -d "$DATABASE" "$@" 2>&1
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

ok_contains() {
    local description=$1
    local output=$2
    local expected=$3
    if [[ $output == *"$expected"* ]]; then
        ok 0 "$description"
    else
        printf '# expected: %s\n# output: %s\n' "$expected" "$output" >&2
        ok 1 "$description"
    fi
}

track_audits() {
    query "INSERT INTO $schema.test_audit_ids
        SELECT audit_id FROM partman.partman_audit
        ON CONFLICT DO NOTHING;" >/dev/null
}

cleanup() {
    if [[ -n $concurrent_pid ]] && kill -0 "$concurrent_pid" 2>/dev/null; then
        kill "$concurrent_pid" 2>/dev/null || true
        wait "$concurrent_pid" 2>/dev/null || true
    fi

    local audit_ids
    audit_ids=$(query "SELECT coalesce(string_agg(audit_id::text, ','), '') FROM $schema.test_audit_ids;" 2>/dev/null) || audit_ids=
    tracked_audit_ids=$audit_ids
    query "DROP TRIGGER IF EXISTS partman_maintenance_failure ON partman.part_config;
        DROP TRIGGER IF EXISTS partman_secondary_audit_failure ON partman.partman_audit;
        DELETE FROM partman.part_config WHERE parent_table LIKE '$schema.%';
        DROP SCHEMA IF EXISTS $schema CASCADE;" >/dev/null 2>&1 || true
    if [[ -n $audit_ids ]]; then
        query "DELETE FROM partman.partman_audit_step WHERE audit_id IN ($audit_ids);
            DELETE FROM partman.partman_audit WHERE audit_id IN ($audit_ids);" >/dev/null 2>&1 || true
    fi
    if [[ -n $tmpdir ]]; then
        rm -rf "$tmpdir"
    fi
}

trap cleanup EXIT

if ! command -v "$PSQL" >/dev/null 2>&1; then
    printf 'Bail out! psql executable not found: %s\n' "$PSQL"
    exit 1
fi

fresh_database=$(query "SELECT NOT EXISTS (SELECT 1 FROM partman.part_config)
    AND NOT EXISTS (SELECT 1 FROM partman.partman_audit)
    AND NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'dblink');") || {
    printf 'Bail out! Could not inspect pg_partman test prerequisites\n'
    exit 1
}
if [[ $fresh_database != t ]]; then
    printf 'Bail out! Use a fresh database with no partition configs, audits, or dblink extension\n'
    exit 1
fi

query "CREATE SCHEMA $schema;
    CREATE TABLE $schema.test_audit_ids (audit_id bigint PRIMARY KEY) DISTRIBUTED BY (audit_id);
    CREATE FUNCTION $schema.fail_maintenance() RETURNS trigger
        LANGUAGE plpgsql
        AS \$\$
        BEGIN
            IF NEW.parent_table = current_setting('partman.maintenance_test_fail_parent', true)
                AND NEW.maintenance_last_run IS NOT NULL THEN
                RAISE EXCEPTION 'injected maintenance failure'
                    USING ERRCODE = '22012', DETAIL = 'injected detail', HINT = 'injected hint';
            END IF;
            RETURN NEW;
        END
        \$\$;
    CREATE TRIGGER partman_maintenance_failure
        BEFORE UPDATE OF maintenance_last_run ON partman.part_config
        FOR EACH ROW EXECUTE FUNCTION $schema.fail_maintenance();" >/dev/null || {
    printf 'Bail out! Could not create test schema and failure trigger\n'
    exit 1
}

create_set() {
    local table_name=$1
    local maintenance_order=$2
    local premake=$3
    query "CREATE TABLE $schema.$table_name (id bigint NOT NULL)
            DISTRIBUTED BY (id) PARTITION BY RANGE (id);
        SELECT partman.create_parent('$schema.$table_name', 'id', '100',
            p_start_partition => '0', p_premake => 1, p_jobmon => false);
        UPDATE partman.part_config
            SET jobmon = false, premake = $premake, maintenance_order = $maintenance_order
            WHERE parent_table = '$schema.$table_name';
        INSERT INTO $schema.$table_name VALUES (150);" >/dev/null || {
        printf 'Bail out! Could not create partition set %s.%s\n' "$schema" "$table_name"
        exit 1
    }
}

create_three() {
    local prefix=$1
    local premake=$2
    create_set "${prefix}_a" 1 "$premake"
    create_set "${prefix}_b" 2 "$premake"
    create_set "${prefix}_c" 3 "$premake"
}

disable_scenario() {
    query "UPDATE partman.part_config SET automatic_maintenance = 'off'
        WHERE parent_table LIKE '$schema.$1_%';" >/dev/null
}

lock_check=(
    -c "SELECT 'lock_check|' || NOT EXISTS (
            SELECT 1 FROM pg_locks
            WHERE pid = pg_backend_pid() AND locktype = 'advisory'
            AND objid::integer = hashtext('pg_partman run_maintenance_proc'));"
)

# An empty configuration is a successful no-op and still releases the lock.
empty_output=$(run_session \
    -c "CALL partman.run_maintenance_proc(p_jobmon := true, p_wait := 0);" \
    "${lock_check[@]}" \
    -c "SELECT 'empty_session|done';")
empty_status=$?
ok "$empty_status" 'Maintenance with no eligible partition sets completes successfully'
ok_contains 'Empty maintenance session remains usable' "$empty_output" 'empty_session|done'
ok_contains 'Empty maintenance releases the advisory lock' "$empty_output" 'lock_check|t'

# Successful maintenance commits every set, records normal audits, and releases the lock.
create_three success 3
success_output=$(run_session \
    -c "CALL partman.run_maintenance_proc(p_jobmon := true, p_wait := 0);" \
    "${lock_check[@]}" \
    -c "SELECT 'success_session|done';")
success_status=$?
ok "$success_status" 'Successful maintenance CALL completes in a top-level session'
ok_contains 'Successful session remains connected for independent lock check' "$success_output" 'success_session|done'
ok_contains 'Successful maintenance releases the advisory lock to another session' "$success_output" 'lock_check|t'
ok_result "$(query "SELECT count(*) = 3 AND bool_and(maintenance_last_run IS NOT NULL)
    FROM partman.part_config WHERE parent_table LIKE '$schema.success_%';")" \
    'Successful maintenance marks every eligible set as maintained'
ok_result "$(query "SELECT to_regclass('$schema.success_a_p400') IS NOT NULL
    AND to_regclass('$schema.success_b_p400') IS NOT NULL
    AND to_regclass('$schema.success_c_p400') IS NOT NULL;")" \
    'Successful maintenance commits all newly created partitions'
ok_result "$(query "SELECT count(*) = 3
        AND count(*) FILTER (WHERE part_table = '$schema.success_a') = 1
        AND count(*) FILTER (WHERE part_table = '$schema.success_b') = 1
        AND count(*) FILTER (WHERE part_table = '$schema.success_c') = 1
        AND bool_and(status = 'OK' AND end_time IS NOT NULL)
    FROM partman.partman_audit WHERE message = 'PARTMAN RUN MAINTENANCE';")" \
    'Successful maintenance records one completed audit per set with the correct parent table'
track_audits
disable_scenario success

# The middle set fails only after four transactional child creations.
create_three middle 4
middle_output=$(run_session \
    -c "SELECT set_config('partman.maintenance_test_fail_parent', '$schema.middle_b', false);" \
    -c "CALL partman.run_maintenance_proc(p_jobmon := true, p_wait := 0);" \
    -c "SELECT 'middle_after_failure|' || (
            to_regclass('$schema.middle_a_p500') IS NOT NULL
            AND to_regclass('$schema.middle_b_p200') IS NULL
            AND to_regclass('$schema.middle_b_p300') IS NULL
            AND to_regclass('$schema.middle_b_p400') IS NULL
            AND to_regclass('$schema.middle_b_p500') IS NULL
            AND to_regclass('$schema.middle_c_p200') IS NULL
            AND (SELECT maintenance_last_run FROM partman.part_config
                WHERE parent_table = '$schema.middle_a') IS NOT NULL
            AND (SELECT maintenance_last_run FROM partman.part_config
                WHERE parent_table = '$schema.middle_b') IS NULL
            AND (SELECT maintenance_last_run FROM partman.part_config
                WHERE parent_table = '$schema.middle_c') IS NULL);" \
    "${lock_check[@]}" \
    -c "CALL partman.run_maintenance_proc(p_jobmon := true, p_wait := 0);" \
    -c "SELECT 'middle_repeated_failure|' || (
            to_regclass('$schema.middle_b_p200') IS NULL
            AND to_regclass('$schema.middle_c_p200') IS NULL);" \
    "${lock_check[@]}" \
    -c "SELECT set_config('partman.maintenance_test_fail_parent', '', false);" \
    -c "CALL partman.run_maintenance_proc(p_jobmon := false, p_wait := 0);" \
    -c "SELECT 'middle_retry|done';")
ok_contains 'Middle-set failure propagates the formatted maintenance SQLSTATE' "$middle_output" 'ERROR:  P0001: injected maintenance failure'
ok_contains 'Middle-set failure preserves original detail in the error message' "$middle_output" 'DETAIL: injected detail'
ok_contains 'Middle-set failure preserves original hint in the error message' "$middle_output" 'HINT: injected hint'
ok_contains 'Middle-set failure identifies the failing qualified parent' "$middle_output" \
    "HINT:  pg_partman run_maintenance failed on parent table: $schema.middle_b"
ok_contains 'First set commits, all failing-set creations roll back, and last set is skipped' "$middle_output" \
    'middle_after_failure|t'
ok_contains 'Failed CALL releases the lock while the original session remains connected' "$middle_output" 'lock_check|t'
ok_contains 'Repeated failure rolls back its work in the same session' "$middle_output" 'middle_repeated_failure|t'
ok_contains 'Retry succeeds in the same session after removing the failure' "$middle_output" 'middle_retry|done'
ok_result "$(query "SELECT to_regclass('$schema.middle_b_p500') IS NOT NULL
    AND to_regclass('$schema.middle_c_p500') IS NOT NULL
    AND (SELECT count(*) = 3 AND bool_and(maintenance_last_run IS NOT NULL)
        FROM partman.part_config WHERE parent_table LIKE '$schema.middle_%');")" \
    'Retry maintains the corrected and previously skipped partition sets'
ok_result "$(query "SELECT count(*) = 2 AND bool_and(status = 'FAILED' AND end_time IS NOT NULL
        AND end_time >= audit_time)
    FROM partman.partman_audit
    WHERE part_table = '$schema.middle_b' AND message = 'PARTMAN RUN MAINTENANCE';")" \
    'Repeated failures each persist a FAILED parent-specific audit with a completion timestamp'
ok_result "$(query "SELECT count(*) = 2 AND bool_and(s.status = 'CRITICAL'
        AND s.step_time IS NOT NULL
        AND s.message LIKE '%Maintenance failed for parent table: $schema.middle_b%'
        AND s.message LIKE '%SQLSTATE: P0001%'
        AND s.message LIKE '%MESSAGE: injected maintenance failure%'
        AND s.message LIKE '%DETAIL: injected detail%'
        AND s.message LIKE '%HINT: injected hint%'
        AND s.message LIKE '%CONTEXT: %fail_maintenance%')
    FROM partman.partman_audit_step s
    JOIN partman.partman_audit a ON a.audit_id = s.audit_id
    WHERE a.part_table = '$schema.middle_b' AND a.message = 'PARTMAN RUN MAINTENANCE';")" \
    'Failure steps persist the parent, SQLSTATE, message, detail, hint, and context'
track_audits
disable_scenario middle

# Failure in the first set prevents all subsequent work and still releases the lock.
create_three first 3
first_output=$(run_session \
    -c "SELECT set_config('partman.maintenance_test_fail_parent', '$schema.first_a', false);" \
    -c "CALL partman.run_maintenance_proc(p_jobmon := true, p_wait := 0);" \
    -c "SELECT 'first_after_failure|' || (
            to_regclass('$schema.first_a_p200') IS NULL
            AND to_regclass('$schema.first_b_p200') IS NULL
            AND to_regclass('$schema.first_c_p200') IS NULL
            AND NOT EXISTS (SELECT 1 FROM partman.part_config
                WHERE parent_table LIKE '$schema.first_%' AND maintenance_last_run IS NOT NULL));" \
    "${lock_check[@]}" \
    -c "SELECT 'first_session|done';")
ok_contains 'First-set failure reports its diagnostics' "$first_output" 'ERROR:  P0001: injected maintenance failure'
ok_contains 'First-set failure identifies the first parent' "$first_output" "parent table: $schema.first_a"
ok_contains 'First-set failure rolls back its work and skips both later sets' "$first_output" 'first_after_failure|t'
ok_contains 'First-set failure releases the advisory lock' "$first_output" 'lock_check|t'
track_audits
disable_scenario first

# Procedure-level disabled logging creates no audit records.
create_three disabled 3
disabled_before=$(query "SELECT coalesce(max(audit_id), 0) FROM partman.partman_audit;")
disabled_output=$(run_session \
    -c "SELECT set_config('partman.maintenance_test_fail_parent', '$schema.disabled_b', false);" \
    -c "CALL partman.run_maintenance_proc(p_jobmon := false, p_wait := 0);" \
    -c "SELECT 'disabled_after_failure|' || (
            to_regclass('$schema.disabled_a_p400') IS NOT NULL
            AND to_regclass('$schema.disabled_b_p200') IS NULL
            AND to_regclass('$schema.disabled_c_p200') IS NULL);" \
    "${lock_check[@]}" \
    -c "SELECT 'disabled_session|done';")
ok_contains 'Disabled logging still reports the original maintenance error' "$disabled_output" \
    'ERROR:  P0001: injected maintenance failure'
ok_contains 'Disabled logging preserves prior work, rolls back the failure, and stops' "$disabled_output" \
    'disabled_after_failure|t'
ok_contains 'Disabled logging still releases the advisory lock' "$disabled_output" 'lock_check|t'
ok_result "$(query "SELECT count(*) = 0 FROM partman.partman_audit WHERE audit_id > $disabled_before;")" \
    'Disabled procedure and per-table logging create no audit records'
disable_scenario disabled

# A partition error retains its message through the existing formatted nested handlers.
create_set nested 1 5
query "TRUNCATE $schema.nested;
    INSERT INTO $schema.nested VALUES (450);
    UPDATE partman.part_config SET ignore_default_data = false
        WHERE parent_table = '$schema.nested';" >/dev/null
nested_output=$(run_session \
    -c "CALL partman.run_maintenance_proc(p_jobmon := false, p_wait := 0);" \
    -c "SELECT 'nested_after_failure|' || (
            to_regclass('$schema.nested_p200') IS NULL
            AND to_regclass('$schema.nested_p300') IS NULL
            AND to_regclass('$schema.nested_p400') IS NULL
            AND (SELECT count(*) = 1 FROM $schema.nested_default));" \
    "${lock_check[@]}" \
    -c "SELECT 'nested_session|done';")
ok_contains 'Nested partition failure preserves the formatted error and message' "$nested_output" \
    'ERROR:  P0001: updated partition constraint for default partition would be violated by some row'
ok_contains 'Nested partition failure identifies the failing parent' "$nested_output" "parent table: $schema.nested"
ok_contains 'Nested partition failure rolls back earlier child creations' "$nested_output" 'nested_after_failure|t'
ok_contains 'Nested partition failure releases the advisory lock' "$nested_output" 'lock_check|t'
query "UPDATE partman.part_config SET automatic_maintenance = 'off'
    WHERE parent_table = '$schema.nested';" >/dev/null

# A secondary audit failure warns without masking the original maintenance error.
create_three secondary 3
query "CREATE FUNCTION $schema.fail_failure_audit() RETURNS trigger
    LANGUAGE plpgsql
    AS \$\$
    BEGIN
        IF NEW.part_table = '$schema.secondary_b' AND NEW.message = 'PARTMAN RUN MAINTENANCE'
            AND NEW.status = 'FAILED' THEN
            RAISE EXCEPTION 'secondary audit failure';
        END IF;
        RETURN NEW;
    END
    \$\$;
    CREATE TRIGGER partman_secondary_audit_failure
        BEFORE UPDATE OF status ON partman.partman_audit
        FOR EACH ROW EXECUTE FUNCTION $schema.fail_failure_audit();" >/dev/null || {
    printf 'Bail out! Could not create secondary audit failure trigger\n'
    exit 1
}
secondary_output=$(run_session \
    -c "SELECT set_config('partman.maintenance_test_fail_parent', '$schema.secondary_b', false);" \
    -c "CALL partman.run_maintenance_proc(p_jobmon := true, p_wait := 0);" \
    -c "SELECT 'secondary_after_failure|' || (
            to_regclass('$schema.secondary_a_p400') IS NOT NULL
            AND to_regclass('$schema.secondary_b_p200') IS NULL
            AND to_regclass('$schema.secondary_c_p200') IS NULL);" \
    "${lock_check[@]}" \
    -c "SELECT 'secondary_session|done';")
ok_contains 'Secondary audit failure is emitted as a warning' "$secondary_output" \
    'Failed to record maintenance error:'
ok_contains 'Secondary audit warning contains the secondary error' "$secondary_output" 'secondary audit failure'
ok_contains 'Secondary audit failure does not mask the propagated SQLSTATE and message' "$secondary_output" \
    'ERROR:  P0001: injected maintenance failure'
ok_contains 'Secondary audit failure retains the original failing-parent hint' "$secondary_output" \
    "parent table: $schema.secondary_b"
ok_contains 'Secondary audit failure does not continue to later partition sets' "$secondary_output" \
    'secondary_after_failure|t'
ok_contains 'Secondary audit failure still releases the advisory lock' "$secondary_output" 'lock_check|t'
ok_result "$(query "SELECT count(*) = 0 FROM partman.partman_audit
    WHERE part_table = '$schema.secondary_b' AND message = 'PARTMAN RUN MAINTENANCE';")" \
    'Failed secondary reporting creates no partial parent-specific failure audit'
query "DROP TRIGGER partman_secondary_audit_failure ON partman.partman_audit;" >/dev/null
track_audits
disable_scenario secondary

# Concurrent calls retain the existing non-blocking lock behavior and ownership.
create_three concurrent 3
tmpdir=$(mktemp -d)
"$PSQL" -X -qAt -v ON_ERROR_STOP=1 -d "$DATABASE" \
    -c "CALL partman.run_maintenance_proc(p_jobmon := false, p_wait := 4);" \
    >"$tmpdir/concurrent-first.log" 2>&1 &
concurrent_pid=$!
lock_seen=1
for _ in $(seq 1 60); do
    lock_result=$(query "SELECT pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc'));") || lock_result=
    if [[ $lock_result == f ]]; then
        lock_seen=0
        break
    elif [[ $lock_result == t ]]; then
        query "SELECT pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));" >/dev/null
    fi
    sleep 0.1
done
ok "$lock_seen" 'Concurrent maintenance holds the established session-level advisory lock'
concurrent_second=$(run_session -c "CALL partman.run_maintenance_proc(p_jobmon := false, p_wait := 0);")
ok_contains 'Concurrent second CALL reports that maintenance is already running' "$concurrent_second" \
    'Partman maintenance procedure already running'
ok_result "$(query "SELECT pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc')) = false;")" \
    'Concurrent second CALL does not release the first session lock'
wait "$concurrent_pid"
concurrent_status=$?
concurrent_pid=
ok "$concurrent_status" 'First concurrent maintenance completes normally'
ok_result "$(query "SELECT to_regclass('$schema.concurrent_a_p400') IS NOT NULL
    AND to_regclass('$schema.concurrent_b_p400') IS NOT NULL
    AND to_regclass('$schema.concurrent_c_p400') IS NOT NULL;")" \
    'First concurrent invocation maintains every set after the second returns'
concurrent_lock=$(query "SELECT pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc'));")
ok_result "$concurrent_lock" 'Successful concurrent invocation releases its advisory lock'
if [[ $concurrent_lock == t ]]; then
    query "SELECT pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));" >/dev/null
fi
track_audits

cleanup
trap - EXIT
global_audit_cleanup=true
if [[ -n $tracked_audit_ids ]]; then
    global_audit_cleanup="NOT EXISTS (SELECT 1 FROM partman.partman_audit WHERE audit_id IN ($tracked_audit_ids))"
fi
ok_result "$(query "SELECT NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = '$schema')
    AND NOT EXISTS (SELECT 1 FROM partman.part_config WHERE parent_table LIKE '$schema.%')
    AND NOT EXISTS (SELECT 1 FROM partman.partman_audit WHERE part_table LIKE '$schema.%')
    AND $global_audit_cleanup;")" \
    'Cleanup removes all test fixtures and tracked audit records'

printf '1..%d\n' "$test_number"
if [[ $failures -ne 0 ]]; then
    exit 1
fi
