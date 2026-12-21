\set ON_ERROR_STOP true
SELECT set_config('search_path', 'partman, public', false);
SELECT plan(8);

SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%'),
    1,
    'Failure with p_jobmon false still writes exactly one procedure audit'
);
SELECT results_eq(
    $$SELECT part_table, status, end_time IS NOT NULL, end_time >= audit_time
        FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%'$$,
    $$VALUES ('partman_test.maintenance_b', 'FAILED', true, true)$$,
    'Failure audit is committed for the second parent'
);
SELECT results_eq(
    $$SELECT s.status, s.message LIKE '%Quarterly and ISO weekly partitioning%',
        s.message LIKE '%CONTEXT:%', s.message LIKE '%DETAIL:%'
        FROM partman.partman_audit_step s
        JOIN partman.partman_audit a ON a.audit_id = s.audit_id
        WHERE a.part_table = 'partman_test.maintenance_b'$$,
    $$VALUES ('CRITICAL', true, true, true)$$,
    'Failure step preserves the original message, context, and detail fields'
);
SELECT ok(
    (SELECT maintenance_last_run IS NOT NULL FROM partman.part_config WHERE parent_table = 'partman_test.maintenance_a'),
    'Successful parent before the failure remains committed'
);
SELECT ok(
    (SELECT maintenance_last_run IS NULL FROM partman.part_config WHERE parent_table = 'partman_test.maintenance_b'),
    'Failing parent remains unmaintained'
);
SELECT ok(
    (SELECT maintenance_last_run IS NULL FROM partman.part_config WHERE parent_table = 'partman_test.maintenance_c'),
    'Procedure stops before the third parent'
);
SELECT ok(pg_catalog.pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc')), 'Failure path releases the procedure lock');
SELECT pg_catalog.pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));
SELECT ok(
    (SELECT count(*) = 0 FROM partman.partman_audit WHERE part_table LIKE 'partman_test.maintenance_%' AND status = 'RUNNING'),
    'Failure path leaves no RUNNING audit'
);

UPDATE partman.part_config SET datetime_string = 'YYYYMMDD' WHERE parent_table = 'partman_test.maintenance_b';
SELECT diag('!!! Run: CALL partman.run_maintenance_proc(p_wait := 0, p_analyze := false, p_jobmon := true); it must succeed !!!');
SELECT * FROM finish();
