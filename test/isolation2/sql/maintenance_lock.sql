CREATE SCHEMA partman_test;
CREATE TABLE partman_test.maintenance_parent (id int NOT NULL) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    'partman_test.maintenance_parent',
    'id',
    '10',
    p_premake := 1,
    p_start_partition := '0',
    p_jobmon := false
);
UPDATE partman.part_config SET premake = 2
WHERE parent_table = 'partman_test.maintenance_parent';
INSERT INTO partman_test.maintenance_parent VALUES (5);

1: SET statement_timeout = '10s';
2: SET statement_timeout = '10s';

1: BEGIN;
1: SELECT pg_try_advisory_xact_lock(hashtext('pg_partman run_maintenance')) AS lock_acquired;

2: SELECT partman.run_maintenance('partman_test.maintenance_parent', p_jobmon := false);
2: SELECT maintenance_last_run IS NULL AS maintenance_skipped
FROM partman.part_config
WHERE parent_table = 'partman_test.maintenance_parent';
2: SELECT to_regclass('partman_test.maintenance_parent_p20') IS NULL AS next_partition_absent;

1: COMMIT;

2: SELECT partman.run_maintenance('partman_test.maintenance_parent', p_jobmon := false);
2: SELECT maintenance_last_run IS NOT NULL AS maintenance_performed
FROM partman.part_config
WHERE parent_table = 'partman_test.maintenance_parent';
2: SELECT to_regclass('partman_test.maintenance_parent_p20') IS NOT NULL AS next_partition_present;

2: DELETE FROM partman.part_config
WHERE parent_table = 'partman_test.maintenance_parent';
2: DROP TABLE partman_test.maintenance_parent;
2: DROP TABLE partman.template_partman_test_maintenance_parent;
2: DROP SCHEMA partman_test;

1q:
2q:
