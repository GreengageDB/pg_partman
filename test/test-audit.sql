\set ON_ERROR_ROLLBACK 1
\set ON_ERROR_STOP true

BEGIN;
SELECT set_config('search_path', 'partman, public', false);
SELECT plan(37);

SELECT has_table('partman', 'partman_audit', 'Audit table exists');
SELECT has_table('partman', 'partman_audit_step', 'Audit step table exists');
SELECT has_index('partman', 'partman_audit', 'partman_audit_part_table_idx', ARRAY['part_table'], 'Audit parent index exists');
SELECT has_index('partman', 'partman_audit', 'partman_audit_audit_time_idx', ARRAY['audit_time'], 'Audit time index exists');
SELECT has_index('partman', 'partman_audit_step', 'partman_audit_step_audit_id_idx', ARRAY['audit_id'], 'Audit step parent index exists');
SELECT ok(EXISTS (
    SELECT 1 FROM pg_catalog.pg_attribute
    WHERE attrelid = 'partman.partman_audit'::regclass AND attname = 'audit_id' AND attidentity = 'a'
), 'Audit ID is GENERATED ALWAYS AS IDENTITY');
SELECT ok(EXISTS (
    SELECT 1 FROM pg_catalog.pg_attribute
    WHERE attrelid = 'partman.partman_audit_step'::regclass AND attname = 'step_id' AND attidentity = 'a'
), 'Audit step ID is GENERATED ALWAYS AS IDENTITY');
SELECT col_is_pk('partman', 'partman_audit', ARRAY['audit_id'], 'Audit primary key exists');
SELECT col_is_pk('partman', 'partman_audit_step', ARRAY['step_id'], 'Audit step primary key exists');
SELECT ok(EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'partman.partman_audit_step'::regclass
        AND conname = 'partman_audit_step_audit_id_fkey'
        AND confrelid = 'partman.partman_audit'::regclass
        AND confdeltype = 'c'
), 'Audit step foreign key has ON DELETE CASCADE metadata');

SELECT has_function('partman', 'partman_add_audit', ARRAY['text', 'text'], 'partman_add_audit exists');
SELECT has_function('partman', 'partman_add_audit_step', ARRAY['bigint', 'text'], 'partman_add_audit_step exists');
SELECT has_function('partman', 'partman_update_audit_step', ARRAY['bigint', 'text', 'text'], 'partman_update_audit_step exists');
SELECT has_function('partman', 'partman_close_audit', ARRAY['bigint'], 'partman_close_audit exists');
SELECT has_function('partman', 'partman_fail_audit', ARRAY['bigint', 'bigint', 'text', 'boolean'], 'partman_fail_audit exists');

CREATE TEMP TABLE audit_test_ids (
    audit_id bigint
    , step_id bigint
    , old_step_time timestamptz
    , failed_end_time timestamptz
    , failed_step_time timestamptz
);
CREATE TEMP TABLE audit_test_close (audit_id bigint);
CREATE TEMP TABLE audit_test_no_step (audit_id bigint);

SELECT pg_sleep(0.02);
DO $$
DECLARE
    v_audit_id bigint;
BEGIN
    SELECT partman.partman_add_audit('audit lifecycle', 'public.audit_test') INTO v_audit_id;
    INSERT INTO audit_test_ids (audit_id) VALUES (v_audit_id);
END
$$;
DO $$
DECLARE
    v_audit_id bigint;
    v_step_id bigint;
BEGIN
    SELECT audit_id INTO v_audit_id FROM audit_test_ids;
    SELECT partman.partman_add_audit_step(v_audit_id, 'initial step') INTO v_step_id;
    UPDATE audit_test_ids SET step_id = v_step_id;
END
$$;

SELECT results_eq(
    $$SELECT message, part_table, status, end_time IS NULL, audit_time > now()
        FROM partman.partman_audit WHERE audit_id = (SELECT audit_id FROM audit_test_ids)$$,
    $$VALUES ('audit lifecycle', 'public.audit_test', 'RUNNING', true, true)$$,
    'partman_add_audit fills all fields using clock_timestamp'
);
SELECT results_eq(
    $$SELECT s.audit_id = a.audit_id, s.message, s.status, s.step_time > now()
        FROM partman.partman_audit_step s JOIN audit_test_ids a ON s.step_id = a.step_id$$,
    $$VALUES (true, 'initial step', 'PENDING', true)$$,
    'partman_add_audit_step fills all fields using clock_timestamp'
);

UPDATE audit_test_ids SET old_step_time = s.step_time
FROM partman.partman_audit_step s WHERE s.step_id = audit_test_ids.step_id;
SELECT pg_sleep(0.02);
DO $$
DECLARE
    v_step_id bigint;
BEGIN
    SELECT step_id INTO v_step_id FROM audit_test_ids;
    PERFORM partman.partman_update_audit_step(v_step_id, 'OK', 'step complete');
END
$$;
SELECT results_eq(
    $$SELECT s.message, s.status, s.step_time > a.old_step_time
        FROM partman.partman_audit_step s JOIN audit_test_ids a ON s.step_id = a.step_id$$,
    $$VALUES ('step complete', 'OK', true)$$,
    'partman_update_audit_step updates fields and timestamp'
);
DO $$
DECLARE
    v_step_id bigint;
BEGIN
    SELECT step_id INTO v_step_id FROM audit_test_ids;
    PERFORM partman.partman_update_audit_step(v_step_id, 'NOTICE', 'notice status');
END
$$;
SELECT is(
    (SELECT status FROM partman.partman_audit_step WHERE step_id = (SELECT step_id FROM audit_test_ids)),
    'NOTICE',
    'Audit steps support NOTICE status'
);

DO $$
DECLARE
    v_ids audit_test_ids;
BEGIN
    SELECT * INTO v_ids FROM audit_test_ids;
    PERFORM partman.partman_fail_audit(v_ids.audit_id, v_ids.step_id, 'non-exception failure', false);
END
$$;
UPDATE audit_test_ids
SET failed_end_time = a.end_time, failed_step_time = s.step_time
FROM partman.partman_audit a, partman.partman_audit_step s
WHERE a.audit_id = audit_test_ids.audit_id AND s.step_id = audit_test_ids.step_id;
SELECT results_eq(
    $$SELECT a.status, a.end_time IS NOT NULL, a.end_time > now()
        FROM partman.partman_audit a JOIN audit_test_ids i ON a.audit_id = i.audit_id$$,
    $$VALUES ('FAILED', true, true)$$,
    'Non-exception failure closes the audit as FAILED'
);
SELECT results_eq(
    $$SELECT s.status, s.message FROM partman.partman_audit_step s JOIN audit_test_ids i ON s.step_id = i.step_id$$,
    $$VALUES ('CRITICAL', 'non-exception failure')$$,
    'Non-exception failure marks the supplied step CRITICAL'
);

DO $$
DECLARE
    v_ids audit_test_ids;
BEGIN
    SELECT * INTO v_ids FROM audit_test_ids;
    RAISE EXCEPTION 'forced audit exception';
EXCEPTION WHEN OTHERS THEN
    PERFORM partman.partman_fail_audit(v_ids.audit_id, v_ids.step_id, 'ERROR: ' || SQLERRM, true);
END
$$;
SELECT results_eq(
    $$SELECT a.end_time = i.failed_end_time, s.step_time = i.failed_step_time, s.message
        FROM audit_test_ids i
        JOIN partman.partman_audit a ON a.audit_id = i.audit_id
        JOIN partman.partman_audit_step s ON s.step_id = i.step_id$$,
    $$VALUES (true, true, 'non-exception failure')$$,
    'Exception-mode failure emits a warning without changing audit records'
);

DO $$
DECLARE
    v_audit_id bigint;
BEGIN
    SELECT partman.partman_add_audit('close audit') INTO v_audit_id;
    INSERT INTO audit_test_close VALUES (v_audit_id);
END
$$;
DO $$
DECLARE
    v_audit_id bigint;
BEGIN
    SELECT audit_id INTO v_audit_id FROM audit_test_close;
    PERFORM partman.partman_close_audit(v_audit_id);
END
$$;
SELECT results_eq(
    $$SELECT part_table IS NULL, status, end_time IS NOT NULL, end_time > now()
        FROM partman.partman_audit WHERE audit_id = (SELECT audit_id FROM audit_test_close)$$,
    $$VALUES (true, 'OK', true, true)$$,
    'partman_close_audit supports a NULL parent and closes with clock_timestamp'
);

DO $$
DECLARE
    v_audit_id bigint;
BEGIN
    SELECT partman.partman_add_audit('failure without step') INTO v_audit_id;
    PERFORM partman.partman_fail_audit(v_audit_id, p_message => 'parent only failure');
    INSERT INTO audit_test_no_step VALUES (v_audit_id);
END
$$;
SELECT results_eq(
    $$SELECT a.status, count(s.step_id)::int
        FROM partman.partman_audit a
        LEFT JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id
        WHERE a.audit_id = (SELECT audit_id FROM audit_test_no_step)
        GROUP BY a.status$$,
    $$VALUES ('FAILED', 0)$$,
    'partman_fail_audit supports a NULL step ID'
);

CREATE SCHEMA partman_test;
CREATE TABLE partman_test.logged_parent (id bigint NOT NULL) PARTITION BY RANGE (id);
CREATE TABLE partman_test.unlogged_parent (id bigint NOT NULL) PARTITION BY RANGE (id);
SELECT partman.create_parent('partman_test.logged_parent', 'id', '10', p_premake => 1, p_jobmon => true);
SELECT partman.create_parent('partman_test.unlogged_parent', 'id', '10', p_premake => 1, p_jobmon => false);
SELECT ok(
    (SELECT count(*) > 0 FROM partman.partman_audit WHERE part_table = 'partman_test.logged_parent'),
    'create_parent writes audit records without pg_jobmon'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table = 'partman_test.unlogged_parent'),
    0,
    'p_jobmon false disables create_parent audit records'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table = 'partman_test.logged_parent' AND status = 'RUNNING'),
    0,
    'Successful create_parent leaves no RUNNING audits'
);
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table = 'partman_test.logged_parent' AND status <> 'OK'),
    0,
    'Successful create_parent closes all audits as OK'
);

SELECT lives_ok($test$
    DO $body$
    DECLARE
        v_sqlstate text;
    BEGIN
        PERFORM partman.create_partition('partman_test.missing_parent', 'id', '10', p_jobmon => true);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
        IF SQLERRM NOT LIKE 'Unable to find given parent table in system catalogs%' OR v_sqlstate <> 'P0001' THEN
            RAISE;
        END IF;
    END
    $body$;
$test$, 'Exception before audit initialization preserves the original error');
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table = 'partman_test.missing_parent'),
    0,
    'Exception before initialization creates no audit record'
);

CREATE TABLE partman_test.exception_parent (created_at timestamptz NOT NULL) PARTITION BY RANGE (created_at);
SELECT partman.create_parent('partman_test.exception_parent', 'created_at', '1 day', p_jobmon => false);
UPDATE partman.part_config SET jobmon = true WHERE parent_table = 'partman_test.exception_parent';
DROP TABLE partman.template_partman_test_exception_parent;
SELECT lives_ok($test$
    DO $body$
    DECLARE
        v_sqlstate text;
    BEGIN
        PERFORM partman.create_partition_time('partman_test.exception_parent', ARRAY[(CURRENT_TIMESTAMP + '100 days'::interval)]);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
        IF SQLERRM NOT LIKE 'Unable to find configured template table in system catalogs%' OR v_sqlstate <> 'P0001' THEN
            RAISE;
        END IF;
    END
    $body$;
$test$, 'Exception after audit initialization preserves the original error');
SELECT is(
    (SELECT count(*)::int FROM partman.partman_audit WHERE part_table = 'partman_test.exception_parent'),
    0,
    'Exception-mode audit records roll back with the failed operation'
);

SELECT lives_ok($test$
    DO $body$
    BEGIN
        PERFORM partman.create_partition('partman_test.missing_unlogged_parent', 'id', '10', p_jobmon => false);
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE 'Unable to find given parent table in system catalogs%' THEN
            RAISE;
        END IF;
    END
    $body$;
$test$, 'Disabled logging still rethrows the original exception');

UPDATE partman.part_config SET automatic_maintenance = 'off';
CREATE TABLE partman_test.maintenance_a (created_at timestamptz NOT NULL) PARTITION BY RANGE (created_at);
CREATE TABLE partman_test.maintenance_b (created_at timestamptz NOT NULL) PARTITION BY RANGE (created_at);
SELECT partman.create_parent('partman_test.maintenance_a', 'created_at', '1 day', p_premake => 1, p_jobmon => false);
SELECT partman.create_parent('partman_test.maintenance_b', 'created_at', '1 day', p_premake => 1, p_jobmon => false);
UPDATE partman.part_config SET maintenance_order = 1, datetime_string = 'YYYY"q"Q' WHERE parent_table = 'partman_test.maintenance_a';
UPDATE partman.part_config SET maintenance_order = 2 WHERE parent_table = 'partman_test.maintenance_b';

SELECT lives_ok(
    $$SELECT partman.run_maintenance(p_jobmon => false)$$,
    'All-parent run_maintenance continues past a failing partition set'
);
SELECT ok(
    (SELECT maintenance_last_run IS NULL FROM partman.part_config WHERE parent_table = 'partman_test.maintenance_a'),
    'All-parent maintenance marks the failing parent unmaintained'
);
SELECT ok(
    (SELECT maintenance_last_run IS NOT NULL FROM partman.part_config WHERE parent_table = 'partman_test.maintenance_b'),
    'All-parent maintenance processes the following parent'
);
SELECT lives_ok($test$
    DO $body$
    DECLARE
        v_sqlstate text;
    BEGIN
        PERFORM partman.run_maintenance('partman_test.maintenance_a', p_jobmon => false);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
        IF SQLERRM NOT LIKE 'Quarterly and ISO weekly partitioning%' OR v_sqlstate <> 'P0001' THEN
            RAISE;
        END IF;
    END
    $body$;
$test$, 'Single-parent run_maintenance rethrows the original error');

SELECT * FROM finish();
ROLLBACK;
