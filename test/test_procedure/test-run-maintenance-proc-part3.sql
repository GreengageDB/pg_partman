\set ON_ERROR_STOP true
SELECT set_config('search_path', 'partman, public', false);
SELECT plan(6);

SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%' AND status = 'OK'),
    3,
    'Recovery run closes one OK audit for each parent'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%' AND status = 'RUNNING'),
    0,
    'Recovery run leaves no RUNNING audits'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%' AND status = 'FAILED'),
    1,
    'Committed failure audit survives the successful recovery run'
);
SELECT is(
    (SELECT count(*)::int FROM partman.part_config WHERE parent_table LIKE 'partman_test.maintenance_%' AND maintenance_last_run IS NOT NULL),
    3,
    'Recovery run processes all parents'
);
SELECT ok(
    (SELECT count(*) = 0 FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%' AND status = 'OK' AND end_time IS NULL),
    'All successful recovery audits have end times'
);
SELECT ok(pg_catalog.pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc')), 'Success path releases the procedure lock');
SELECT pg_catalog.pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));

SELECT * FROM finish();

SELECT partman.config_cleanup('partman_test.maintenance_a');
SELECT partman.config_cleanup('partman_test.maintenance_b');
SELECT partman.config_cleanup('partman_test.maintenance_c');
DROP SCHEMA partman_test CASCADE;
DELETE FROM partman.partman_audit_step WHERE audit_id IN (
    SELECT audit_id FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%'
);
DELETE FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%';
