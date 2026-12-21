#!/usr/bin/env bash
set -euo pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DATABASE=${PGDATABASE:-postgres}
DBUSER=${PGUSER:-$(id -un)}
PSQL=${PSQL:-psql}
PG_PROVE=${PG_PROVE:-pg_prove}

usage() {
    cat <<EOF
Usage: $0 [GROUP ...|all]

Groups:
  time-daily
  time-weekly
  time-source-table
  id-source-table
  time-epoch-weekly-native
  time-async
  maintenance-failure
  audit-concurrency

With no arguments, all groups run sequentially. PGHOST, PGPORT, PGPASSWORD,
PGDATABASE, and PGUSER are honored. Disable pg_partman background maintenance
for the target database before running these tests.
EOF
}

run_test() {
    local file=$1
    printf '\n>>> pg_prove %s\n' "$file"
    "$PG_PROVE" -d "$DATABASE" -U "$DBUSER" -ovf "$TEST_DIR/$file"
}

run_call() {
    local statement=$1
    printf '\n>>> %s\n' "$statement"
    "$PSQL" -d "$DATABASE" -U "$DBUSER" -v ON_ERROR_STOP=1 -c "$statement"
}

run_call_failure() {
    local statement=$1
    local expected_sqlstate=$2
    local expected_hint=$3
    local output
    local status

    printf '\n>>> %s (expected failure)\n' "$statement"
    set +e
    output=$("$PSQL" -d "$DATABASE" -U "$DBUSER" -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "$statement" 2>&1)
    status=$?
    set -e
    printf '%s\n' "$output"

    if [[ $status -eq 0 ]]; then
        printf 'Expected CALL to fail, but it succeeded\n' >&2
        exit 1
    fi
    if [[ $output != *"ERROR:  $expected_sqlstate:"* ]]; then
        printf 'Expected SQLSTATE %s was not returned\n' "$expected_sqlstate" >&2
        exit 1
    fi
    if [[ $output != *"$expected_hint"* ]]; then
        printf 'Expected error hint was not returned: %s\n' "$expected_hint" >&2
        exit 1
    fi
}

check_ready() {
    local extension_schema
    local test_schema

    extension_schema=$("$PSQL" -d "$DATABASE" -U "$DBUSER" -Atc \
        "SELECT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pg_partman'")
    if [[ $extension_schema != partman ]]; then
        printf 'pg_partman must be installed in schema partman, not %s\n' "${extension_schema:-<missing>}" >&2
        exit 1
    fi

    test_schema=$("$PSQL" -d "$DATABASE" -U "$DBUSER" -Atc \
        "SELECT 1 FROM pg_namespace WHERE nspname = 'partman_test'")
    if [[ $test_schema == 1 ]]; then
        printf 'Schema partman_test already exists; clean up the failed test before rerunning.\n' >&2
        exit 1
    fi
}

time_daily() {
    run_test test-time-procedure-daily-part1.sql
    run_call "CALL partman.partition_data_proc('partman_test.time_taptest_table', p_wait := 0)"
    run_test test-time-procedure-daily-part2.sql
    run_call "CALL partman.undo_partition_proc('partman_test.time_taptest_table', p_keep_table := false, p_target_table := 'partman_test.time_taptest_table_target', p_wait := 0)"
    run_test test-time-procedure-daily-part3.sql
}

time_weekly() {
    run_test test-time-procedure-weekly-part1.sql
    run_call "CALL partman.reapply_constraints_proc('partman_test.time_taptest_table', p_drop_constraints := true, p_apply_constraints := true)"
    run_test test-time-procedure-weekly-part2.sql
}

time_source_table() {
    run_test test-time-procedure-source-table-part1.sql
    run_call "CALL partman.partition_data_proc('partman_test.time_taptest_table', p_wait := 0, p_source_table := 'partman_test.time_taptest_table_source')"
    run_test test-time-procedure-source-table-part2.sql
    run_call "CALL partman.run_maintenance_proc()"
    run_test test-time-procedure-source-table-part3.sql
    run_call "CALL partman.undo_partition_proc('partman_test.time_taptest_table', p_keep_table := false, p_wait := 0, p_target_table := 'partman_test.time_taptest_table_target')"
    run_test test-time-procedure-source-table-part4.sql
}

id_source_table() {
    run_test test-id-procedure-source-table-part1.sql
    run_call "CALL partman.partition_data_proc('partman_test.id_taptest_table', p_wait := 0, p_source_table := 'partman_test.id_taptest_table_source')"
    run_test test-id-procedure-source-table-part2.sql
    run_call "CALL partman.run_maintenance_proc()"
    run_test test-id-procedure-source-table-part3.sql
    run_call "CALL partman.undo_partition_proc('partman_test.id_taptest_table', p_target_table := 'partman_test.id_taptest_table_target', p_keep_table := false)"
    run_test test-id-procedure-source-table-part4.sql
}

time_epoch_weekly_native() {
    run_test test-time-procedure-epoch-weekly-native-part1.sql
    run_call "CALL partman.partition_data_proc('partman_test.time_taptest_table', p_wait := 0, p_source_table := 'partman_test.time_taptest_table_source')"
    run_test test-time-procedure-epoch-weekly-native-part2.sql
    run_call "CALL partman.run_maintenance_proc()"
    run_test test-time-procedure-epoch-weekly-native-part3.sql
    run_call "CALL partman.undo_partition_proc('partman_test.time_taptest_table', p_keep_table := false, p_wait := 0, p_target_table := 'partman_test.time_taptest_table_target')"
    run_test test-time-procedure-epoch-weekly-native-part4.sql
}

time_async() {
    run_test test-time-procedure-async-part1.sql
    run_call "CALL partman.partition_data_async('partman_test.time_taptest_table', p_loop_count := 1, p_interval := '6 hours', p_wait := 0)"
    run_test test-time-procedure-async-part2.sql
    run_call "CALL partman.partition_data_async('partman_test.time_taptest_table', p_loop_count := 1, p_interval := '6 hours', p_wait := 0)"
    run_test test-time-procedure-async-part3.sql
    run_call "CALL partman.partition_data_async('partman_test.time_taptest_table', p_loop_count := 6, p_interval := '6 hours', p_wait := 0)"
    run_test test-time-procedure-async-part4.sql
    run_call "CALL partman.partition_data_async('partman_test.time_taptest_table', p_interval := '6 hours', p_wait := 0)"
    run_test test-time-procedure-async-part5.sql
    run_call "CALL partman.undo_partition_proc('partman_test.time_taptest_table', p_target_table := 'partman_test.undo_taptest', p_loop_count := 20, p_interval := '6 hours', p_wait := 0, p_keep_table := false)"
    run_test test-time-procedure-async-part6.sql
}

maintenance_failure() {
    run_test test-run-maintenance-proc-part1.sql
    run_call_failure \
        "CALL partman.run_maintenance_proc(p_wait := 0, p_jobmon := false)" \
        "P0001" \
        "pg_partman run_maintenance failed on parent table: partman_test.maintenance_b"
    run_test test-run-maintenance-proc-part2.sql
    run_call "CALL partman.run_maintenance_proc(p_wait := 0, p_analyze := false, p_jobmon := true)"
    run_test test-run-maintenance-proc-part3.sql
}

audit_concurrency() {
    local pids=()
    local pid

    for i in $(seq 1 12); do
        "$PSQL" -d "$DATABASE" -U "$DBUSER" -q -v ON_ERROR_STOP=1 -c "DO \$\$ DECLARE a bigint; s bigint; BEGIN a := partman.partman_add_audit('concurrent audit', 'partman_test.audit_concurrency_$i'); s := partman.partman_add_audit_step(a, 'step'); PERFORM partman.partman_update_audit_step(s, 'OK', 'Done'); PERFORM partman.partman_close_audit(a); END \$\$;" &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then
            printf 'Concurrent audit transaction failed\n' >&2
            exit 1
        fi
    done
    run_test test-audit-concurrency.sql
}

run_group() {
    local group=$1
    printf '\n=== %s ===\n' "$group"
    check_ready
    case $group in
        time-daily) time_daily ;;
        time-weekly) time_weekly ;;
        time-source-table) time_source_table ;;
        id-source-table) id_source_table ;;
        time-epoch-weekly-native) time_epoch_weekly_native ;;
        time-async) time_async ;;
        maintenance-failure) maintenance_failure ;;
        audit-concurrency) audit_concurrency ;;
        *)
            printf 'Unknown group: %s\n' "$group" >&2
            usage >&2
            exit 2
            ;;
    esac
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi

if [[ $# -eq 0 || ${1:-} == all ]]; then
    groups=(time-daily time-weekly time-source-table id-source-table time-epoch-weekly-native time-async maintenance-failure audit-concurrency)
else
    groups=("$@")
fi

for group in "${groups[@]}"; do
    run_group "$group"
done
