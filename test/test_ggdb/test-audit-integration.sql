-- pg_partman in partman, dblink in dblink, pgTAP in public; BGW and pg_jobmon absent.
-- Run via pg_prove/psql in autocommit mode. Procedures in this test commit.
-- Use a fresh test database; the test removes only the audit IDs it creates.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT no_plan();

SELECT 'partman_audit_it_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
SELECT set_config('partman.audit_test_id', :'test_id', false);
CREATE SCHEMA :"test_id";

CREATE TEMP TABLE partman_audit_test_ids (
    label text
    , audit_id bigint
) DISTRIBUTED BY (audit_id);
CREATE TEMP TABLE partman_audit_test_errors (
    label text
    , sqlstate text
    , error_message text
) DISTRIBUTED BY (label);

SELECT is_empty(
    $$SELECT extname FROM pg_extension WHERE extname = 'pg_jobmon'$$,
    'Integration prerequisite: pg_jobmon is not installed'
);

-- Successful time-based creation without pg_jobmon: operation names, parent names,
-- steps, final statuses, timestamps, and real partitions are all recorded.
CREATE TABLE :"test_id".success_time (
    id bigint NOT NULL
    , ts timestamptz NOT NULL
) DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.success_time'
    , 'ts'
    , '1 day'
    , p_start_partition := date_trunc('day', current_timestamp)::text
    , p_premake := 1
    , p_jobmon := true
);
SELECT is(
    (SELECT message FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.success_time'
     ORDER BY audit_id LIMIT 1),
    'PARTMAN SETUP PARENT: ' || current_setting('partman.audit_test_id') || '.success_time',
    'Successful creation: original setup description is preserved'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.success_time'),
    2::bigint,
    'Successful creation: setup and nested child creation own separate audits'
);
SELECT ok(
    (SELECT bool_and(status = 'OK' AND end_time IS NOT NULL AND end_time >= audit_time)
     FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.success_time'),
    'Successful creation: both audits are OK with completion timestamps'
);
SELECT ok(
    (SELECT bool_and(s.status = 'OK') FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.success_time'
       AND a.message = 'PARTMAN SETUP PARENT: ' || current_setting('partman.audit_test_id') || '.success_time'
       AND s.message = 'Done'),
    'Successful creation: initial setup step completes'
);
SELECT ok(
    (SELECT bool_and(s.status = 'OK') FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.success_time'
       AND a.message = 'PARTMAN CREATE TABLE: ' || current_setting('partman.audit_test_id') || '.success_time'
       AND s.message = 'Done'),
    'Successful creation: child creation steps complete'
);
SELECT ok(
    (SELECT count(*) > 0 FROM partman.show_partitions(
        current_setting('partman.audit_test_id') || '.success_time')),
    'Successful creation: real child partitions exist'
);

-- Disabled logging must not need an autonomous connection, including nested creation.
SELECT set_config('pg_partman.audit_conninfo', 'host=/tmp port=1 connect_timeout=1', false);
CREATE TABLE :"test_id".disabled_id (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.disabled_id'
    , 'id'
    , '100'
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := false
);
RESET pg_partman.audit_conninfo;
SELECT ok(
    (SELECT count(*) > 0 FROM partman.show_partitions(
        current_setting('partman.audit_test_id') || '.disabled_id')),
    'Disabled logging: partition creation succeeds with an unreachable audit connection'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.disabled_id'),
    0::bigint,
    'Disabled logging: no audit records are created'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.disabled_id'),
    0::bigint,
    'Disabled logging: no audit steps are created'
);

-- A successful operation inside a rolled-back transaction leaves committed audit history.
CREATE TABLE :"test_id".rollback_anchor (id integer) DISTRIBUTED BY (id);
BEGIN;
CREATE TABLE :"test_id".rollback_parent (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.rollback_parent'
    , 'id'
    , '100'
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := true
);
INSERT INTO :"test_id".rollback_anchor VALUES (1);
ROLLBACK;
SELECT is(
    (SELECT count(*) FROM :"test_id".rollback_anchor),
    0::bigint,
    'Explicit rollback: ordinary caller changes roll back'
);
SELECT ok(
    to_regclass(current_setting('partman.audit_test_id') || '.rollback_parent') IS NULL,
    'Explicit rollback: partitioned table and its children roll back'
);
SELECT is_empty(
    format($$SELECT parent_table FROM partman.part_config WHERE parent_table = %L$$,
        current_setting('partman.audit_test_id') || '.rollback_parent'),
    'Explicit rollback: part_config changes roll back'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.rollback_parent'
       AND status = 'OK' AND end_time IS NOT NULL),
    2::bigint,
    'Explicit rollback: successful autonomous audits and completion status survive'
);
SELECT ok(
    (SELECT count(*) >= 2 FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.rollback_parent'),
    'Explicit rollback: autonomous steps survive'
);

-- Real ID partition attachment failure after audit and step initialization.
CREATE TABLE :"test_id".failing_id (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.failing_id'
    , 'id'
    , '100'
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := false
);
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.failing_id';
INSERT INTO :"test_id".failing_id VALUES (250);
SELECT count(*) AS failing_children_before
FROM partman.show_partitions(current_setting('partman.audit_test_id') || '.failing_id') \gset
DO $$
DECLARE
    v_state text;
    v_message text;
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.failing_id', ARRAY[200]::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors
        VALUES ('after_step', v_state, v_message);
    END;
END
$$;
SELECT ok(
    EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'after_step'),
    'Failure after step: original partition error reaches the caller'
);
SELECT ok(
    (SELECT a.status = 'RUNNING' AND a.end_time IS NULL FROM partman.partman_audit a
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.failing_id'
       AND a.message = 'PARTMAN CREATE TABLE: ' || current_setting('partman.audit_test_id') || '.failing_id'),
    'Failure after step: audit remains unchanged by exception-mode failure reporting'
);
SELECT is(
    (SELECT s.status FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.failing_id'
       AND s.message LIKE 'Creating new partition%'),
    'PENDING',
    'Failure after step: active step remains PENDING'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.failing_id'
       AND s.message LIKE 'ERROR: %'),
    0::bigint,
    'Failure after step: original diagnostic is not written to the audit step'
);
SELECT is(
    (SELECT count(*) FROM partman.show_partitions(
        current_setting('partman.audit_test_id') || '.failing_id')),
    :failing_children_before::bigint,
    'Failure after step: transactional child creation rolls back'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit a
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.failing_id'
       AND a.status = 'RUNNING' AND a.end_time IS NULL),
    1::bigint,
    'Failure after step: unchanged audit survives the caught exception'
);

-- NULL partition arrays fail after audit creation but before the first normal step.
SELECT coalesce(max(audit_id), 0) AS before_no_step
FROM partman.partman_audit \gset
DO $$
DECLARE
    v_state text;
    v_message text;
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.failing_id', NULL::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors
        VALUES ('before_step', v_state, v_message);
    END;
END
$$;
SELECT ok(
    (SELECT error_message LIKE '%FOREACH%'
     FROM partman_audit_test_errors WHERE label = 'before_step'),
    'Failure before step: original FOREACH error is not masked'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.audit_id > :before_no_step
       AND a.part_table = current_setting('partman.audit_test_id') || '.failing_id'),
    0::bigint,
    'Failure before step: no synthetic early diagnostic step is created'
);
SELECT ok(
    (SELECT a.status = 'RUNNING' AND a.end_time IS NULL
     FROM partman.partman_audit a
     WHERE a.audit_id > :before_no_step
       AND a.part_table = current_setting('partman.audit_test_id') || '.failing_id'),
    'Failure before step: audit remains unchanged by exception-mode failure reporting'
);

-- A type mismatch fails after logging is enabled but before an audit ID is assigned.
CREATE TABLE :"test_id".before_audit_id (
    id bigint NOT NULL
    , control_text text
) DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.before_audit_id'
    , 'id'
    , '100'
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := false
);
UPDATE partman.part_config SET control = 'control_text', jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.before_audit_id';
SELECT coalesce(max(audit_id), 0) AS before_no_audit
FROM partman.partman_audit \gset
DO $$
DECLARE
    v_state text;
    v_message text;
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.before_audit_id', ARRAY[0]::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors
        VALUES ('before_audit', v_state, v_message);
    END;
END
$$;
SELECT ok(
    (SELECT error_message LIKE 'ERROR: Given parent table is not set up for id/serial partitioning%'
     FROM partman_audit_test_errors WHERE label = 'before_audit'),
    'Failure before audit: original diagnostic is preserved without a NULL-identifier failure'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit WHERE audit_id > :before_no_audit),
    0::bigint,
    'Failure before audit: no synthetic audit record is created'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step WHERE audit_id > :before_no_audit),
    0::bigint,
    'Failure before audit: no synthetic audit step is created'
);

-- The same failure with logging disabled creates no records and no secondary audit error.
UPDATE partman.part_config SET jobmon = false
WHERE parent_table = current_setting('partman.audit_test_id') || '.failing_id';
SELECT coalesce(max(audit_id), 0) AS before_disabled_failure
FROM partman.partman_audit \gset
SELECT set_config('pg_partman.audit_conninfo', 'host=/tmp port=1 connect_timeout=1', false);
DO $$
DECLARE
    v_state text;
    v_message text;
BEGIN
    BEGIN
        PERFORM partman.create_partition_id(
            current_setting('partman.audit_test_id') || '.failing_id', NULL::bigint[]);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors
        VALUES ('disabled_failure', v_state, v_message);
    END;
END
$$;
RESET pg_partman.audit_conninfo;
SELECT is(
    (SELECT error_message FROM partman_audit_test_errors WHERE label = 'disabled_failure'),
    (SELECT error_message FROM partman_audit_test_errors WHERE label = 'before_step'),
    'Failure with logging disabled: original exception is preserved without a secondary audit error'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit WHERE audit_id > :before_disabled_failure),
    0::bigint,
    'Failure with logging disabled: no audit records are created'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step WHERE audit_id > :before_disabled_failure),
    0::bigint,
    'Failure with logging disabled: no audit steps are created'
);

-- Datetime overflow reports a logical failed audit and returns normally.
CREATE TABLE :"test_id".logical_time (id bigint NOT NULL, ts timestamptz NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.logical_time'
    , 'ts'
    , '1 day'
    , p_start_partition := date_trunc('day', current_timestamp)::text
    , p_premake := 1
    , p_jobmon := false
);
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.logical_time';
SELECT partman.create_partition_time(
    current_setting('partman.audit_test_id') || '.logical_time'
    , ARRAY['294276-12-31 23:00:00+00'::timestamptz]
) AS logical_result \gset
SELECT is(
    :'logical_result'::boolean,
    false,
    'Logical failure: partition function returns false without raising an exception'
);
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.logical_time'
       AND message = 'PARTMAN CREATE TABLE: ' || current_setting('partman.audit_test_id') || '.logical_time'),
    'FAILED',
    'Logical failure: audit is marked FAILED without exception propagation'
);
SELECT ok(
    (SELECT s.status = 'CRITICAL' AND s.message LIKE 'Child partition creation after time % skipped'
     FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.logical_time'
       AND s.message LIKE 'Child partition creation after time%'),
    'Logical failure: previously recorded overflow diagnostic is preserved'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.logical_time'
       AND s.message = 'Done' AND s.status = 'OK'),
    1::bigint,
    'Logical failure: normal execution continues through the no-partition step'
);
SELECT ok(
    EXISTS (SELECT 1 FROM partman.part_config
        WHERE parent_table = current_setting('partman.audit_test_id') || '.logical_time'),
    'Logical failure: caller transaction and configuration remain usable'
);

-- Additional constraints: standalone ownership, caller ownership, and drop coverage.
CREATE TABLE :"test_id".constraints_id (
    id bigint NOT NULL
    , col2 integer
) DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.constraints_id'
    , 'id'
    , '100'
    , p_constraint_cols := ARRAY['col2']
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := false
);
INSERT INTO :"test_id".constraints_id VALUES (1, 10), (2, 20);
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.constraints_id';
SELECT partition_schemaname || '.' || partition_tablename AS constraints_child
FROM partman.show_partitions(current_setting('partman.audit_test_id') || '.constraints_id', 'ASC')
LIMIT 1 \gset
SELECT partman.apply_constraints(
    current_setting('partman.audit_test_id') || '.constraints_id'
    , p_child_table := :'constraints_child'
);
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.constraints_id'
       AND message = 'PARTMAN CREATE CONSTRAINT: ' || current_setting('partman.audit_test_id') || '.constraints_id'),
    'OK',
    'Constraint application: standalone audit closes successfully'
);
SELECT ok(
    EXISTS (SELECT 1 FROM pg_constraint
        WHERE conrelid = :'constraints_child'::regclass AND conname LIKE 'partmanconstr_%'),
    'Constraint application: actual child constraint exists'
);
SELECT partman.partman_add_audit(
    'PARTMAN NESTED CONSTRAINT SUCCESS: ' || current_setting('partman.audit_test_id')
    , current_setting('partman.audit_test_id') || '.constraints_id'
) AS nested_success_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('nested_success', :nested_success_audit);
SELECT partman.apply_constraints(
    current_setting('partman.audit_test_id') || '.constraints_id'
    , p_child_table := :'constraints_child'
    , p_job_id := :nested_success_audit
);
SELECT is(
    (SELECT status FROM partman.partman_audit WHERE audit_id = :nested_success_audit),
    'RUNNING',
    'Nested constraint application: caller-owned audit is not closed prematurely'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :nested_success_audit),
    2::bigint,
    'Nested constraint application: steps reuse the caller audit'
);
SELECT partman.partman_close_audit(:nested_success_audit);
SELECT partman.drop_constraints(
    current_setting('partman.audit_test_id') || '.constraints_id'
    , :'constraints_child'
);
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.constraints_id'
       AND message = 'PARTMAN DROP CONSTRAINT: ' || current_setting('partman.audit_test_id') || '.constraints_id'),
    'OK',
    'Constraint drop: standalone audit closes successfully'
);
SELECT is_empty(
    format($$SELECT conname FROM pg_constraint
        WHERE conrelid = %L::regclass AND conname LIKE 'partmanconstr_%%'$$, :'constraints_child'),
    'Constraint drop: actual managed constraint is removed'
);

-- Nested failure reuses the supplied audit without modifying it; an unrelated audit is untouched.
CREATE TABLE :"test_id".nested_json (id bigint NOT NULL, col2 json)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.nested_json'
    , 'id'
    , '100'
    , p_constraint_cols := ARRAY['col2']
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := false
);
INSERT INTO :"test_id".nested_json VALUES (1, '{}');
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.nested_json';
SELECT partition_schemaname || '.' || partition_tablename AS nested_json_child
FROM partman.show_partitions(current_setting('partman.audit_test_id') || '.nested_json', 'ASC')
LIMIT 1 \gset
SELECT partman.partman_add_audit(
    'PARTMAN NESTED CONSTRAINT FAILURE: ' || current_setting('partman.audit_test_id')
    , current_setting('partman.audit_test_id') || '.nested_json'
) AS nested_failure_audit \gset
SELECT partman.partman_add_audit(
    'PARTMAN UNRELATED CONTROL: ' || current_setting('partman.audit_test_id')
) AS unrelated_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('nested_failure', :nested_failure_audit);
INSERT INTO partman_audit_test_ids VALUES ('unrelated', :unrelated_audit);
SELECT set_config('partman.audit_test_child', :'nested_json_child', false);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'nested_failure');
    v_state text;
    v_message text;
BEGIN
    BEGIN
        PERFORM partman.apply_constraints(
            current_setting('partman.audit_test_id') || '.nested_json'
            , p_child_table => current_setting('partman.audit_test_child')
            , p_job_id => v_audit_id
        );
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors VALUES ('nested_failure', v_state, v_message);
    END;
END
$$;
SELECT ok(
    EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'nested_failure'),
    'Nested failure: original constraint error reaches the caller'
);
SELECT ok(
    (SELECT status = 'RUNNING' AND end_time IS NULL
     FROM partman.partman_audit WHERE audit_id = :nested_failure_audit),
    'Nested failure: supplied audit remains unchanged'
);
SELECT ok(
    (SELECT count(*) = 2 AND bool_and(
        (s.status = 'OK' AND s.message = 'Done') OR
        (s.status = 'PENDING'
            AND s.message = 'Applying additional constraints: Applying new constraint on column: col2'))
     FROM partman.partman_audit_step s
     WHERE s.audit_id = :nested_failure_audit),
    'Nested failure: completed and active audit steps retain their expected values'
);
SELECT ok(
    (SELECT status = 'RUNNING' AND end_time IS NULL
     FROM partman.partman_audit WHERE audit_id = :unrelated_audit),
    'Nested failure: unrelated audit remains unchanged'
);

-- Privilege reapplication shares the parent audit; standalone application owns its audit.
CREATE TABLE :"test_id".privileges_id (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.privileges_id'
    , 'id'
    , '100'
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := false
);
UPDATE partman.part_config SET jobmon = true
WHERE parent_table = current_setting('partman.audit_test_id') || '.privileges_id';
SELECT partman.reapply_privileges(current_setting('partman.audit_test_id') || '.privileges_id');
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.privileges_id'
       AND message LIKE 'PARTMAN RE-APPLYING PRIVILEGES%'),
    'OK',
    'Privilege reapplication: parent audit closes successfully'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.part_table = current_setting('partman.audit_test_id') || '.privileges_id'
       AND a.message LIKE 'PARTMAN RE-APPLYING PRIVILEGES%'),
    (SELECT count(*) FROM partman.show_partitions(
        current_setting('partman.audit_test_id') || '.privileges_id', p_include_default := true)),
    'Privilege reapplication: every child step belongs to the parent audit'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.privileges_id'
       AND message LIKE 'PARTMAN APPLYING PRIVILEGES TO CHILD TABLE:%'),
    0::bigint,
    'Privilege reapplication: nested calls create no duplicate audits'
);
SELECT partition_schemaname AS privileges_child_schema
    , partition_tablename AS privileges_child_table
FROM partman.show_partitions(current_setting('partman.audit_test_id') || '.privileges_id', 'ASC')
LIMIT 1 \gset
SELECT partman.apply_privileges(
    :'privileges_child_schema'
    , 'privileges_id'
    , :'privileges_child_schema'
    , :'privileges_child_table'
);
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.privileges_id'
       AND message LIKE 'PARTMAN APPLYING PRIVILEGES TO CHILD TABLE:%'),
    'OK',
    'Standalone privilege application: owned audit closes successfully'
);

-- Maintenance-level p_jobmon and per-partition part_config.jobmon remain independent.
CREATE TABLE :"test_id".maintenance_on (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
CREATE TABLE :"test_id".maintenance_off (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(current_setting('partman.audit_test_id') || '.maintenance_on',
    'id', '100', p_start_partition := '0', p_premake := 1, p_jobmon := false);
SELECT partman.create_partition(current_setting('partman.audit_test_id') || '.maintenance_off',
    'id', '100', p_start_partition := '0', p_premake := 1, p_jobmon := false);
UPDATE partman.part_config SET automatic_maintenance = 'off'
WHERE parent_table LIKE current_setting('partman.audit_test_id') || '.%'
  AND parent_table NOT IN (
    current_setting('partman.audit_test_id') || '.maintenance_on',
    current_setting('partman.audit_test_id') || '.maintenance_off'
  );
UPDATE partman.part_config SET jobmon = true, premake = 4
WHERE parent_table = current_setting('partman.audit_test_id') || '.maintenance_on';
UPDATE partman.part_config SET jobmon = false, premake = 4
WHERE parent_table = current_setting('partman.audit_test_id') || '.maintenance_off';
INSERT INTO :"test_id".maintenance_on VALUES (100);
INSERT INTO :"test_id".maintenance_off VALUES (100);
SELECT coalesce(max(audit_id), 0) AS before_maintenance
FROM partman.partman_audit \gset
SELECT partman.run_maintenance(p_jobmon := true);
INSERT INTO partman_audit_test_ids
SELECT 'maintenance_function', audit_id FROM partman.partman_audit
WHERE audit_id > :before_maintenance AND message = 'PARTMAN RUN MAINTENANCE';
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE audit_id > :before_maintenance AND message = 'PARTMAN RUN MAINTENANCE'),
    1::bigint,
    'Maintenance: p_jobmon true creates one global audit'
);
SELECT ok(
    (SELECT status = 'OK' AND end_time IS NOT NULL
     FROM partman.partman_audit
     WHERE audit_id > :before_maintenance AND message = 'PARTMAN RUN MAINTENANCE'),
    'Maintenance: global audit completes successfully'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.audit_id > :before_maintenance AND a.message = 'PARTMAN RUN MAINTENANCE'
       AND ((s.message = 'Running maintenance loop' AND s.status = 'PENDING')
         OR (s.message LIKE 'Partition maintenance finished.%' AND s.status = 'OK'))),
    2::bigint,
    'Maintenance: expected global steps are related to the global audit'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE audit_id > :before_maintenance
       AND part_table = current_setting('partman.audit_test_id') || '.maintenance_on'
       AND message = 'PARTMAN CREATE TABLE: ' || current_setting('partman.audit_test_id') || '.maintenance_on'
       AND status = 'OK'),
    4::bigint,
    'Maintenance: enabled partition set logs and closes its own child-creation audit'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.maintenance_off'),
    0::bigint,
    'Maintenance: disabled partition set creates no audit despite global logging'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit_step s
     JOIN partman.partman_audit a ON a.audit_id = s.audit_id
     WHERE a.audit_id > :before_maintenance AND a.message = 'PARTMAN RUN MAINTENANCE'
       AND s.message LIKE 'Creating new partition%'),
    0::bigint,
    'Maintenance: nested child steps do not leak into the global audit'
);
UPDATE partman.part_config SET premake = 8
WHERE parent_table IN (
    current_setting('partman.audit_test_id') || '.maintenance_on',
    current_setting('partman.audit_test_id') || '.maintenance_off'
);
INSERT INTO :"test_id".maintenance_on VALUES (500);
INSERT INTO :"test_id".maintenance_off VALUES (500);
SELECT coalesce(max(audit_id), 0) AS before_maintenance_off
FROM partman.partman_audit \gset
SELECT partman.run_maintenance(p_jobmon := false);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE audit_id > :before_maintenance_off AND message = 'PARTMAN RUN MAINTENANCE'),
    0::bigint,
    'Maintenance with global logging disabled: no global audit is created'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE audit_id > :before_maintenance_off
       AND part_table = current_setting('partman.audit_test_id') || '.maintenance_on'
       AND status = 'OK'),
    8::bigint,
    'Maintenance with global logging disabled: enabled partition set still logs independently'
);
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE audit_id > :before_maintenance_off
       AND part_table = current_setting('partman.audit_test_id') || '.maintenance_off'),
    0::bigint,
    'Maintenance with global logging disabled: disabled partition set remains silent'
);

-- ID and time retention create audits only when actual work is performed.
CREATE TABLE :"test_id".retention_id (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(current_setting('partman.audit_test_id') || '.retention_id',
    'id', '100', p_start_partition := '0', p_premake := 3, p_jobmon := false);
INSERT INTO :"test_id".retention_id VALUES (350);
UPDATE partman.part_config SET jobmon = true, retention = '100'
WHERE parent_table = current_setting('partman.audit_test_id') || '.retention_id';
SELECT partman.drop_partition_id(current_setting('partman.audit_test_id') || '.retention_id') AS retention_id_dropped \gset
SELECT ok(:retention_id_dropped > 0, 'ID retention: old partitions are actually dropped');
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.retention_id'
       AND message = 'PARTMAN DROP ID PARTITION: ' || current_setting('partman.audit_test_id') || '.retention_id'),
    'OK',
    'ID retention: audit closes successfully'
);
SELECT ok(
    EXISTS (SELECT 1 FROM partman.partman_audit_step s
        JOIN partman.partman_audit a ON a.audit_id = s.audit_id
        WHERE a.part_table = current_setting('partman.audit_test_id') || '.retention_id'
          AND s.message LIKE '% partitions dropped.' AND s.status = 'OK'),
    'ID retention: completion step records the operation'
);

CREATE TABLE :"test_id".retention_time (id bigint NOT NULL, ts timestamptz NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.retention_time'
    , 'ts'
    , '1 day'
    , p_start_partition := (date_trunc('day', current_timestamp) - interval '5 days')::text
    , p_premake := 4
    , p_jobmon := false
);
UPDATE partman.part_config SET jobmon = true, retention = '1 day'
WHERE parent_table = current_setting('partman.audit_test_id') || '.retention_time';
SELECT partman.drop_partition_time(current_setting('partman.audit_test_id') || '.retention_time') AS retention_time_dropped \gset
SELECT ok(:retention_time_dropped > 0, 'Time retention: old partitions are actually dropped');
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.retention_time'
       AND message = 'PARTMAN DROP TIME PARTITION: ' || current_setting('partman.audit_test_id') || '.retention_time'),
    'OK',
    'Time retention: audit closes successfully'
);

-- Function and procedure data movement workflows retain their original behavior.
CREATE TABLE :"test_id".data_id (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(current_setting('partman.audit_test_id') || '.data_id',
    'id', '100', p_start_partition := '0', p_premake := 1, p_jobmon := true);
INSERT INTO :"test_id".data_id VALUES (1000);
SELECT partman.partition_data_id(current_setting('partman.audit_test_id') || '.data_id') AS data_rows_moved \gset
SELECT is(:data_rows_moved::bigint, 1::bigint, 'Data partitioning function: row moves out of the default partition');
SELECT is_empty(
    format($$SELECT id FROM %I.data_id_default$$, current_setting('partman.audit_test_id')),
    'Data partitioning function: default partition is empty afterward'
);

CREATE TABLE :"test_id".data_time (id bigint NOT NULL, ts timestamptz NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_partition(
    current_setting('partman.audit_test_id') || '.data_time'
    , 'ts'
    , '1 day'
    , p_start_partition := date_trunc('day', current_timestamp)::text
    , p_premake := 1
    , p_jobmon := true
);
INSERT INTO :"test_id".data_time
VALUES (1, date_trunc('day', current_timestamp) + interval '10 days');
CALL partman.partition_data_proc(
    current_setting('partman.audit_test_id') || '.data_time'
    , p_loop_count := 10
    , p_wait := 0
    , p_quiet := true
);
SELECT pass('Data partitioning procedure: real procedure workflow completes');
SELECT is_empty(
    format($$SELECT id FROM %I.data_time_default$$, current_setting('partman.audit_test_id')),
    'Data partitioning procedure: default partition is empty afterward'
);

-- Subpartition setup and stop_sub_partition cover subpartition management logging.
CREATE TABLE :"test_id".subpart_id (id bigint NOT NULL, subid bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition(current_setting('partman.audit_test_id') || '.subpart_id',
    'id', '100', p_start_partition := '0', p_premake := 1, p_jobmon := false);
SELECT partman.create_sub_parent(
    current_setting('partman.audit_test_id') || '.subpart_id'
    , 'subid'
    , '10'
    , p_declarative_check := 'yes'
    , p_start_partition := '0'
    , p_premake := 1
    , p_jobmon := true
);
SELECT ok(
    EXISTS (SELECT 1 FROM partman.part_config_sub
        WHERE sub_parent = current_setting('partman.audit_test_id') || '.subpart_id'),
    'Subpartition management: subpartition configuration is created'
);
SELECT partman.stop_sub_partition(
    current_setting('partman.audit_test_id') || '.subpart_id', p_jobmon := true);
SELECT is_empty(
    format($$SELECT sub_parent FROM partman.part_config_sub WHERE sub_parent = %L$$,
        current_setting('partman.audit_test_id') || '.subpart_id'),
    'Subpartition management: stop_sub_partition removes the configuration'
);
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.subpart_id'
       AND message = 'PARTMAN STOP SUBPARTITIONING: ' || current_setting('partman.audit_test_id') || '.subpart_id'),
    'OK',
    'Subpartition management: stop operation audit completes successfully'
);

-- Undo function and procedure workflows move data and close their own audits.
CREATE TABLE :"test_id".undo_id (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
CREATE TABLE :"test_id".undo_target (LIKE :"test_id".undo_id) DISTRIBUTED BY (id);
SELECT partman.create_partition(current_setting('partman.audit_test_id') || '.undo_id',
    'id', '100', p_start_partition := '0', p_premake := 1, p_jobmon := true);
INSERT INTO :"test_id".undo_id VALUES (1), (2);
SELECT partitions_undone AS undo_partitions
    , rows_undone AS undo_rows
FROM partman.undo_partition(
    current_setting('partman.audit_test_id') || '.undo_id'
    , current_setting('partman.audit_test_id') || '.undo_target'
    , p_loop_count := 20
    , p_keep_table := false
) \gset
SELECT is(:undo_rows::bigint, 2::bigint, 'Undo function: all rows move to the target table');
SELECT is(:undo_partitions, 3, 'Undo function: all children including the default are removed');
SELECT is(
    (SELECT status FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.undo_id'
       AND message = 'PARTMAN UNDO PARTITIONING: ' || current_setting('partman.audit_test_id') || '.undo_id'),
    'OK',
    'Undo function: audit closes successfully'
);
SELECT is(
    (SELECT count(*) FROM :"test_id".undo_target),
    2::bigint,
    'Undo function: target contains the expected rows'
);

CREATE TABLE :"test_id".undo_proc_id (id bigint NOT NULL)
DISTRIBUTED BY (id) PARTITION BY RANGE (id);
CREATE TABLE :"test_id".undo_proc_target (LIKE :"test_id".undo_proc_id) DISTRIBUTED BY (id);
SELECT partman.create_partition(current_setting('partman.audit_test_id') || '.undo_proc_id',
    'id', '100', p_start_partition := '0', p_premake := 1, p_jobmon := true);
INSERT INTO :"test_id".undo_proc_id VALUES (3), (4);
CALL partman.undo_partition_proc(
    current_setting('partman.audit_test_id') || '.undo_proc_id'
    , current_setting('partman.audit_test_id') || '.undo_proc_target'
    , p_loop_count := 20
    , p_keep_table := false
    , p_wait := 0
    , p_quiet := true
);
SELECT is(
    (SELECT count(*) FROM :"test_id".undo_proc_target),
    2::bigint,
    'Undo procedure: target contains the expected rows'
);
SELECT ok(
    (SELECT bool_and(status = 'OK' AND end_time IS NOT NULL) FROM partman.partman_audit
     WHERE part_table = current_setting('partman.audit_test_id') || '.undo_proc_id'
       AND message = 'PARTMAN UNDO PARTITIONING: ' || current_setting('partman.audit_test_id') || '.undo_proc_id'),
    'Undo procedure: all batch audits close successfully after procedure commits'
);

-- Procedure-based maintenance preserves one global audit per partition-set invocation.
SELECT coalesce(max(audit_id), 0) AS before_maintenance_proc
FROM partman.partman_audit \gset
SELECT count(*) AS maintenance_proc_expected
FROM partman.part_config WHERE automatic_maintenance = 'on' AND undo_in_progress = false \gset
CALL partman.run_maintenance_proc(p_jobmon := true, p_wait := 0);
INSERT INTO partman_audit_test_ids
SELECT 'maintenance_procedure', audit_id FROM partman.partman_audit
WHERE audit_id > :before_maintenance_proc AND message = 'PARTMAN RUN MAINTENANCE';
SELECT is(
    (SELECT count(*) FROM partman.partman_audit
     WHERE audit_id > :before_maintenance_proc AND message = 'PARTMAN RUN MAINTENANCE'),
    :maintenance_proc_expected::bigint,
    'Maintenance procedure: each maintained partition set produces one global audit'
);
SELECT ok(
    (SELECT bool_and(status = 'OK' AND end_time IS NOT NULL)
     FROM partman.partman_audit
     WHERE audit_id > :before_maintenance_proc AND message = 'PARTMAN RUN MAINTENANCE'),
    'Maintenance procedure: all global audits complete successfully'
);

-- Track global audits and every operation associated with this unique test schema.
INSERT INTO partman_audit_test_ids
SELECT 'schema_operation', a.audit_id
FROM partman.partman_audit a
WHERE a.part_table LIKE current_setting('partman.audit_test_id') || '.%'
  AND NOT EXISTS (SELECT 1 FROM partman_audit_test_ids i WHERE i.audit_id = a.audit_id);

DELETE FROM partman.partman_audit_step
WHERE audit_id IN (SELECT audit_id FROM partman_audit_test_ids);
DELETE FROM partman.partman_audit
WHERE audit_id IN (SELECT audit_id FROM partman_audit_test_ids);
SELECT is_empty(
    $$SELECT s.step_id FROM partman.partman_audit_step s
      JOIN partman_audit_test_ids i ON i.audit_id = s.audit_id$$,
    'Integration cleanup: all test-created steps are removed'
);
SELECT is_empty(
    $$SELECT a.audit_id FROM partman.partman_audit a
      JOIN partman_audit_test_ids i ON i.audit_id = a.audit_id$$,
    'Integration cleanup: all test-created audits are removed'
);
SELECT is_empty(
    format($$SELECT audit_id FROM partman.partman_audit
        WHERE part_table LIKE %L$$, current_setting('partman.audit_test_id') || '.%'),
    'Integration cleanup: no audit history remains for the unique test schema'
);

SELECT * FROM finish();
