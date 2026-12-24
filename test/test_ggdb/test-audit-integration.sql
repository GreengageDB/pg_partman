-- pg_partman in partman, pgTAP in public; BGW, dblink and pg_jobmon absent.
-- Run in autocommit mode, preferably in a fresh database.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT no_plan();

SELECT 'partman_audit_it_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
SELECT set_config('partman.audit_test_id', :'test_id', false);
CREATE SCHEMA :"test_id";
CREATE TEMP TABLE audit_test_ids (audit_id bigint PRIMARY KEY) DISTRIBUTED BY (audit_id);
CREATE TEMP TABLE audit_test_errors (
    label text
    , sqlstate text
    , message text
) DISTRIBUTED BY (label);

-- Reuse the standard create_parent ID fixture throughout the integration test.
CREATE FUNCTION pg_temp.make_id_set(p_name text, p_jobmon boolean DEFAULT false, p_premake integer DEFAULT 1) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
    v_schema text := current_setting('partman.audit_test_id');
BEGIN
    EXECUTE format('CREATE TABLE %I.%I (id bigint NOT NULL, col2 integer) DISTRIBUTED BY (id) PARTITION BY RANGE (id)',
        v_schema, p_name);
    PERFORM partman.create_parent(format('%I.%I', v_schema, p_name), 'id', '100',
        p_start_partition => '0', p_premake => p_premake, p_jobmon => p_jobmon);
END
$$;

SELECT is_empty($$SELECT extname FROM pg_extension WHERE extname IN ('dblink', 'pg_jobmon')$$,
    'Integration requires neither dblink nor pg_jobmon');

-- Real child creation closes its standalone audits and creates partitions.
SELECT pg_temp.make_id_set('success', true);
SELECT ok((SELECT count(*) >= 2 AND bool_and(status = 'OK' AND end_time IS NOT NULL)
    FROM partman.partman_audit
    WHERE part_table = current_setting('partman.audit_test_id') || '.success'),
    'Partition setup and nested child creation complete their own audits');
SELECT ok((SELECT count(*) > 0 FROM partman.show_partitions(
    current_setting('partman.audit_test_id') || '.success')),
    'Audited partition setup creates real children');
SELECT ok((SELECT bool_and(s.status = 'OK' AND s.message = 'Done')
    FROM partman.partman_audit_step s
    JOIN partman.partman_audit a USING (audit_id)
    WHERE a.part_table = current_setting('partman.audit_test_id') || '.success'),
    'Successful setup and child steps record Done');

SELECT pg_temp.make_id_set('disabled', false);
SELECT is_empty(format($$SELECT audit_id FROM partman.partman_audit WHERE part_table = %L$$,
    current_setting('partman.audit_test_id') || '.disabled'),
    'Disabled logging creates no audit history');

-- A genuine attachment failure after step initialization propagates unchanged,
-- while its local audit and child creation roll back with the subtransaction.
SELECT pg_temp.make_id_set('failing', false);
INSERT INTO :"test_id".failing VALUES (250, 1);
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.failing';
DO $$
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.failing', ARRAY[200]::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO audit_test_errors VALUES ('after_step', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok((SELECT message LIKE '%updated partition constraint for default partition%'
    FROM audit_test_errors WHERE label = 'after_step'),
    'Failure after step initialization preserves the original partition error');
SELECT is_empty(format($$SELECT audit_id FROM partman.partman_audit WHERE part_table = %L$$,
    current_setting('partman.audit_test_id') || '.failing'),
    'Failed child creation leaves no partial audit');
SELECT ok(to_regclass(current_setting('partman.audit_test_id') || '.failing_p200') IS NULL,
    'Failed child creation rolls back its partition');

-- Failures before a step and before audit initialization must not be masked.
DO $$
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.failing', NULL::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO audit_test_errors VALUES ('before_step', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok((SELECT message LIKE '%FOREACH expression must not be null%'
    FROM audit_test_errors WHERE label = 'before_step'),
    'Failure before the first step preserves the original diagnostic');
SELECT pg_temp.make_id_set('before_audit', false);
ALTER TABLE :"test_id".before_audit ADD COLUMN control_text text;
UPDATE partman.part_config SET control = 'control_text', jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.before_audit';
DO $$
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.before_audit', ARRAY[0]::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO audit_test_errors VALUES ('before_audit', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok((SELECT message LIKE '%Given parent table is not set up for id/serial partitioning%'
    FROM audit_test_errors WHERE label = 'before_audit'),
    'Failure before audit initialization is not replaced by a NULL-ID error');
SELECT is_empty(format($$SELECT audit_id FROM partman.partman_audit WHERE part_table = %L$$,
    current_setting('partman.audit_test_id') || '.before_audit'),
    'Failure before audit initialization creates no synthetic history');

UPDATE partman.part_config SET jobmon = false
WHERE parent_table = current_setting('partman.audit_test_id') || '.failing';
DO $$
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.failing', NULL::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO audit_test_errors VALUES ('disabled_failure', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT is((SELECT message FROM audit_test_errors WHERE label = 'disabled_failure'),
    (SELECT message FROM audit_test_errors WHERE label = 'before_step'),
    'Disabled logging propagates the same original failure');

-- A handled logical failure persists a FAILED audit and returns false normally.
CREATE TABLE :"test_id".logical_time (id bigint NOT NULL, ts timestamptz NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_parent(current_setting('partman.audit_test_id') || '.logical_time',
    'ts', '1 day', p_start_partition := date_trunc('day', current_timestamp)::text,
    p_premake := 1, p_jobmon := false);
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.logical_time';
SELECT partman.create_partition_time(current_setting('partman.audit_test_id') || '.logical_time',
    ARRAY['294276-12-31 23:00:00+00'::timestamptz]) AS logical_result \gset
SELECT is(:'logical_result'::boolean, false, 'Logical partition failure returns false');
SELECT ok(EXISTS (
    SELECT 1 FROM partman.partman_audit a
    JOIN partman.partman_audit_step s USING (audit_id)
    WHERE a.part_table = current_setting('partman.audit_test_id') || '.logical_time'
      AND a.message = 'PARTMAN CREATE TABLE: ' || current_setting('partman.audit_test_id') || '.logical_time'
      AND a.status = 'FAILED' AND a.end_time IS NOT NULL
      AND s.status = 'CRITICAL' AND s.message LIKE 'Child partition creation after time % skipped'
), 'Logical failure persists its FAILED audit and diagnostic');

-- Nested operations reuse the caller audit; success does not close it early.
SELECT pg_temp.make_id_set('constraints', false);
INSERT INTO :"test_id".constraints VALUES (1, 10);
UPDATE partman.part_config SET jobmon = true, constraint_cols = ARRAY['col2']
WHERE parent_table = current_setting('partman.audit_test_id') || '.constraints';
SELECT partition_schemaname || '.' || partition_tablename AS constraints_child
FROM partman.show_partitions(current_setting('partman.audit_test_id') || '.constraints', 'ASC')
LIMIT 1 \gset
SELECT partman.partman_add_audit('nested constraint test',
    current_setting('partman.audit_test_id') || '.constraints') AS nested_audit \gset
INSERT INTO audit_test_ids VALUES (:nested_audit);
SELECT partman.apply_constraints(current_setting('partman.audit_test_id') || '.constraints',
    p_child_table := :'constraints_child', p_job_id := :nested_audit);
SELECT ok((SELECT status = 'RUNNING' AND end_time IS NULL
    FROM partman.partman_audit WHERE audit_id = :nested_audit)
    AND (SELECT count(*) = 2 FROM partman.partman_audit_step WHERE audit_id = :nested_audit),
    'Nested constraint application reuses and leaves open the caller audit');
SELECT ok(EXISTS (SELECT 1 FROM pg_constraint
    WHERE conrelid = :'constraints_child'::regclass AND conname LIKE 'partmanconstr_%'),
    'Nested constraint application creates the real child constraint');
SELECT partman.partman_close_audit(:nested_audit);

-- Nested failures preserve the original exception and roll back partial steps.
CREATE TABLE :"test_id".nested_json (id bigint NOT NULL, col2 json)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_parent(current_setting('partman.audit_test_id') || '.nested_json',
    'id', '100', p_constraint_cols := ARRAY['col2'], p_start_partition := '0',
    p_premake := 1, p_jobmon := false);
INSERT INTO :"test_id".nested_json VALUES (1, '{}'), (100, '{}');
UPDATE partman.part_config SET jobmon = true, optimize_constraint = 0
WHERE parent_table = current_setting('partman.audit_test_id') || '.nested_json';
SELECT partition_schemaname || '.' || partition_tablename AS nested_json_child
FROM partman.show_partitions(current_setting('partman.audit_test_id') || '.nested_json', 'ASC')
LIMIT 1 \gset
SELECT set_config('partman.audit_test_child', :'nested_json_child', false);
SELECT partman.partman_add_audit('nested failure test',
    current_setting('partman.audit_test_id') || '.nested_json') AS nested_failure_audit \gset
INSERT INTO audit_test_ids VALUES (:nested_failure_audit);
DO $$
BEGIN
    BEGIN
        PERFORM partman.apply_constraints(current_setting('partman.audit_test_id') || '.nested_json',
            p_child_table => current_setting('partman.audit_test_child'),
            p_job_id => (SELECT audit_id FROM audit_test_ids
                ORDER BY audit_id DESC LIMIT 1));
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO audit_test_errors VALUES ('nested_failure', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM audit_test_errors WHERE label = 'nested_failure')
    AND (SELECT status = 'RUNNING' AND end_time IS NULL
    FROM partman.partman_audit WHERE audit_id = :nested_failure_audit)
    AND NOT EXISTS (SELECT 1 FROM partman.partman_audit_step WHERE audit_id = :nested_failure_audit),
    'Nested failure propagates and leaves no partial caller-owned steps');

-- Reapplication has one parent audit, not one nested audit per child.
SELECT coalesce(max(audit_id), 0) AS before_privileges FROM partman.partman_audit \gset
SELECT pg_temp.make_id_set('privileges', false);
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.privileges';
SELECT partman.reapply_privileges(current_setting('partman.audit_test_id') || '.privileges');
SELECT count(*) AS privileges_expected FROM partman.show_partitions(
    current_setting('partman.audit_test_id') || '.privileges', p_include_default := true) \gset
SELECT ok((SELECT a.status = 'OK'
        AND (SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = a.audit_id)
            = :privileges_expected
    FROM partman.partman_audit a
    WHERE a.audit_id > :before_privileges
        AND a.part_table = current_setting('partman.audit_test_id') || '.privileges'
        AND a.message LIKE 'PARTMAN RE-APPLYING PRIVILEGES%'),
    'Privilege reapplication records every child under one completed audit');
SELECT is_empty(format($$SELECT audit_id FROM partman.partman_audit
    WHERE audit_id > %s AND part_table = %L
      AND message LIKE 'PARTMAN APPLYING PRIVILEGES TO CHILD TABLE:%%'$$,
    :before_privileges, current_setting('partman.audit_test_id') || '.privileges'),
    'Nested privilege calls create no duplicate audits');

-- Global and per-set maintenance logging remain independent.
SELECT pg_temp.make_id_set('maintenance_on', false);
SELECT pg_temp.make_id_set('maintenance_off', false);
UPDATE partman.part_config SET automatic_maintenance = 'off'
WHERE parent_table LIKE current_setting('partman.audit_test_id') || '.%';
UPDATE partman.part_config SET automatic_maintenance = 'on', premake = 4,
    jobmon = parent_table = current_setting('partman.audit_test_id') || '.maintenance_on'
WHERE parent_table IN (current_setting('partman.audit_test_id') || '.maintenance_on',
    current_setting('partman.audit_test_id') || '.maintenance_off');
INSERT INTO :"test_id".maintenance_on VALUES (100, 1);
INSERT INTO :"test_id".maintenance_off VALUES (100, 1);
SELECT coalesce(max(audit_id), 0) AS before_maintenance FROM partman.partman_audit \gset
SELECT partman.run_maintenance(p_jobmon := true);
INSERT INTO audit_test_ids SELECT audit_id FROM partman.partman_audit
WHERE audit_id > :before_maintenance AND message = 'PARTMAN RUN MAINTENANCE';
SELECT ok((SELECT count(*) = 1 AND bool_and(status = 'OK' AND end_time IS NOT NULL)
    FROM partman.partman_audit
    WHERE audit_id > :before_maintenance AND message = 'PARTMAN RUN MAINTENANCE'),
    'Maintenance creates one completed global audit');
SELECT ok((SELECT count(*) = 4 AND bool_and(status = 'OK')
    FROM partman.partman_audit
    WHERE audit_id > :before_maintenance
      AND part_table = current_setting('partman.audit_test_id') || '.maintenance_on'),
    'Enabled partition set records each maintenance child creation');
SELECT is_empty(format($$SELECT audit_id FROM partman.partman_audit
    WHERE audit_id > %s AND part_table = %L$$,
    :before_maintenance, current_setting('partman.audit_test_id') || '.maintenance_off'),
    'Per-set logging stays disabled despite global logging');

-- Retention logs actual work together with its completion step.
SELECT pg_temp.make_id_set('retention', false, 3);
UPDATE partman.part_config SET jobmon = true, retention = '100'
WHERE parent_table = current_setting('partman.audit_test_id') || '.retention';
INSERT INTO :"test_id".retention VALUES (350, 1);
SELECT partman.drop_partition_id(current_setting('partman.audit_test_id') || '.retention') AS dropped \gset
SELECT ok(:dropped > 0, 'Retention drops old partitions');
SELECT ok(EXISTS (
    SELECT 1 FROM partman.partman_audit a JOIN partman.partman_audit_step s USING (audit_id)
    WHERE a.part_table = current_setting('partman.audit_test_id') || '.retention'
      AND a.message = 'PARTMAN DROP ID PARTITION: ' || current_setting('partman.audit_test_id') || '.retention'
      AND a.status = 'OK' AND s.status = 'OK' AND s.message LIKE '% partitions dropped.'
), 'Retention audit records its completed operation');

INSERT INTO audit_test_ids SELECT a.audit_id FROM partman.partman_audit a
WHERE a.part_table LIKE current_setting('partman.audit_test_id') || '.%'
ON CONFLICT DO NOTHING;
DELETE FROM partman.partman_audit_step WHERE audit_id IN (SELECT audit_id FROM audit_test_ids);
DELETE FROM partman.partman_audit WHERE audit_id IN (SELECT audit_id FROM audit_test_ids);
DELETE FROM partman.part_config WHERE parent_table LIKE current_setting('partman.audit_test_id') || '.%';
DROP SCHEMA :"test_id" CASCADE;
SELECT is_empty(format($$SELECT audit_id FROM partman.partman_audit WHERE part_table LIKE %L$$,
    current_setting('partman.audit_test_id') || '.%'),
    'Cleanup removes all integration audit history');
SELECT * FROM finish();
