\set ON_ERROR_STOP true
SELECT set_config('search_path', 'partman, public', false);
SELECT plan(3);

SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table LIKE 'partman_test.audit_concurrency_%' AND status = 'OK'),
    12,
    'Twelve concurrent audit transactions all close successfully'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit_step s
        JOIN partman.partman_audit a ON a.audit_id = s.audit_id
        WHERE a.part_table LIKE 'partman_test.audit_concurrency_%' AND s.status = 'OK'),
    12,
    'Twelve concurrent audit steps all complete successfully'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table LIKE 'partman_test.audit_concurrency_%' AND status <> 'OK'),
    0,
    'Concurrent audit transactions leave no non-OK records'
);

SELECT * FROM finish();
DELETE FROM partman.partman_audit_step WHERE audit_id IN (
    SELECT audit_id FROM partman.partman_audit WHERE part_table LIKE 'partman_test.audit_concurrency_%'
);
DELETE FROM partman.partman_audit WHERE part_table LIKE 'partman_test.audit_concurrency_%';
