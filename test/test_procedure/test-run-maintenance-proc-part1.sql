\set ON_ERROR_STOP true
SELECT set_config('search_path', 'partman, public', false);
SELECT plan(4);

CREATE SCHEMA partman_test;
CREATE TABLE partman_test.maintenance_a (created_at timestamptz NOT NULL) PARTITION BY RANGE (created_at);
CREATE TABLE partman_test.maintenance_b (created_at timestamptz NOT NULL) PARTITION BY RANGE (created_at);
CREATE TABLE partman_test.maintenance_c (created_at timestamptz NOT NULL) PARTITION BY RANGE (created_at);
SELECT partman.create_parent('partman_test.maintenance_a', 'created_at', '1 day', p_premake => 1, p_jobmon => false);
SELECT partman.create_parent('partman_test.maintenance_b', 'created_at', '1 day', p_premake => 1, p_jobmon => false);
SELECT partman.create_parent('partman_test.maintenance_c', 'created_at', '1 day', p_premake => 1, p_jobmon => false);

UPDATE partman.part_config SET maintenance_order = 1 WHERE parent_table = 'partman_test.maintenance_a';
UPDATE partman.part_config SET maintenance_order = 2, datetime_string = 'YYYY"q"Q' WHERE parent_table = 'partman_test.maintenance_b';
UPDATE partman.part_config SET maintenance_order = 3 WHERE parent_table = 'partman_test.maintenance_c';

SELECT results_eq(
    $$SELECT parent_table FROM partman.part_config
        WHERE parent_table LIKE 'partman_test.maintenance_%'
        ORDER BY maintenance_order$$,
    ARRAY['partman_test.maintenance_a', 'partman_test.maintenance_b', 'partman_test.maintenance_c']::text[],
    'Maintenance parents have deterministic processing order'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%'),
    0,
    'Fixture starts without audit records'
);
SELECT is(
    (SELECT count(*)::int FROM partman.part_config WHERE parent_table LIKE 'partman_test.maintenance_%' AND maintenance_last_run IS NULL),
    3,
    'Fixture starts with all parents unmaintained'
);
SELECT ok(pg_catalog.pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc')), 'Procedure lock is initially available');
SELECT pg_catalog.pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));

SELECT diag('!!! Run: CALL partman.run_maintenance_proc(p_wait := 0, p_jobmon := false); it must fail on maintenance_b !!!');
SELECT * FROM finish();
