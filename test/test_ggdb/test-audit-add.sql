-- pg_partman in partman, dblink in dblink, pgTAP in public; BGW disabled.
-- Run via pg_prove/psql in autocommit mode. Audit records commit independently.
-- Use a fresh test database; the test removes only the audit IDs it creates.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT plan(32);

SELECT 'partman_add_audit_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
SELECT set_config('partman.audit_test_id', :'test_id', false);

CREATE TEMP TABLE partman_audit_test_ids (
    label text
    , audit_id bigint
    , expected_message text
    , expected_part_table text
) DISTRIBUTED BY (label);
CREATE TEMP TABLE partman_audit_test_data (id integer) DISTRIBUTED BY (id);

-- Basic operation: explicit message and table name must produce one RUNNING record
-- whose returned ID, timestamps, message, and table name match the input.
SELECT partman.partman_add_audit(:'test_id' || ':basic', 'public.test_table') AS audit_id \gset
INSERT INTO partman_audit_test_ids
VALUES ('basic', :audit_id, :'test_id' || ':basic', 'public.test_table');
SELECT ok(:audit_id > 0, 'Basic: generated audit_id returned');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :audit_id),
    :'test_id' || ':basic', 'Basic: message preserved');
SELECT is((SELECT part_table FROM partman.partman_audit WHERE audit_id = :audit_id),
    'public.test_table', 'Basic: part_table preserved');
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :audit_id),
    'RUNNING', 'Basic: status is RUNNING');
SELECT ok((SELECT audit_time IS NOT NULL FROM partman.partman_audit WHERE audit_id = :audit_id),
    'Basic: audit_time populated');
SELECT ok((SELECT end_time IS NULL FROM partman.partman_audit WHERE audit_id = :audit_id),
    'Basic: end_time is NULL');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :audit_id),
    1::bigint, 'Basic: exactly one audit record created');

-- Default arguments: omitting p_part_table must store NULL.
SELECT partman.partman_add_audit(:'test_id' || ':default') AS audit_id \gset
INSERT INTO partman_audit_test_ids VALUES ('default', :audit_id, :'test_id' || ':default', NULL);
SELECT ok((SELECT part_table IS NULL FROM partman.partman_audit WHERE audit_id = :audit_id),
    'Default: part_table defaults to NULL');

-- NULL input: a NULL message is valid and must remain NULL in the audit record.
SELECT partman.partman_add_audit(NULL) AS audit_id \gset
INSERT INTO partman_audit_test_ids VALUES ('null_message', :audit_id, NULL, NULL);
SELECT ok((SELECT message IS NULL FROM partman.partman_audit WHERE audit_id = :audit_id),
    'NULL message is stored as NULL');

-- Caller rollback: the ordinary insert must roll back with the caller's transaction,
-- while the independently committed audit record must remain visible.
BEGIN;
INSERT INTO partman_audit_test_data VALUES (1);
SELECT partman.partman_add_audit(:'test_id' || ':rollback') AS audit_id \gset
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES ('rollback', :audit_id, :'test_id' || ':rollback', NULL);
SELECT is((SELECT count(*) FROM partman_audit_test_data), 0::bigint,
    'Rollback: caller data modification rolled back');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :audit_id), 1::bigint,
    'Rollback: audit record survives');

-- Subtransaction rollback: an exception caught by a PL/pgSQL block rolls back its
-- local work, but must not remove the audit record created before the exception.
DO $$
DECLARE
    v_audit_id bigint;
    v_message text := current_setting('partman.audit_test_id') || ':subtransaction';
BEGIN
    BEGIN
        v_audit_id := partman.partman_add_audit(v_message);
        RAISE EXCEPTION 'deliberate subtransaction rollback';
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_ids
        VALUES ('subtransaction', v_audit_id, v_message, NULL);
    END;
END
$$;
SELECT audit_id AS audit_id FROM partman_audit_test_ids WHERE label = 'subtransaction' \gset
SELECT ok((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :audit_id) = 1,
    'Subtransaction: audit record survives caught exception');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :audit_id),
    :'test_id' || ':subtransaction', 'Subtransaction: returned ID identifies preserved record');

-- Cross-session visibility: a separate dblink session must see the committed audit
-- record while its creator's transaction is still open and after that transaction rolls back.
BEGIN;
SELECT partman.partman_add_audit(:'test_id' || ':visibility') AS audit_id \gset
SELECT message AS visible_message FROM dblink.dblink(
    partman._partman_audit_conninfo(),
    format('SELECT message FROM partman.partman_audit WHERE audit_id = %s', :audit_id),
    true
) AS t (message text) \gset
SELECT is(:'visible_message', :'test_id' || ':visibility',
    'Visibility: second session sees record before caller rollback');
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES ('visibility', :audit_id, :'test_id' || ':visibility', NULL);
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :audit_id), 1::bigint,
    'Visibility: record remains after caller rollback');

-- Timestamp correctness: three calls in one transaction and PL/pgSQL invocation are
-- separated by sleeps, so their clock_timestamp() values must increase with actual elapsed time.
BEGIN;
DO $$
DECLARE
    v_audit_id bigint;
    v_message text;
BEGIN
    FOR i IN 1..3 LOOP
        v_message := current_setting('partman.audit_test_id') || ':timestamp_' || i;
        v_audit_id := partman.partman_add_audit(v_message);
        INSERT INTO partman_audit_test_ids
        VALUES ('timestamp_' || i, v_audit_id, v_message, NULL);
        IF i < 3 THEN
            PERFORM pg_sleep(0.1);
        END IF;
    END LOOP;
END
$$;
COMMIT;
SELECT is((SELECT count(*) FROM partman_audit_test_ids WHERE label LIKE 'timestamp_%'), 3::bigint,
    'Timestamp: three records created in one transaction and function invocation');
SELECT ok((SELECT a2.audit_time > a1.audit_time
    FROM partman.partman_audit a1
    JOIN partman_audit_test_ids i1 ON i1.audit_id = a1.audit_id AND i1.label = 'timestamp_1'
    JOIN partman_audit_test_ids i2 ON i2.label = 'timestamp_2'
    JOIN partman.partman_audit a2 ON a2.audit_id = i2.audit_id),
    'Timestamp: second operation has a later actual timestamp');
SELECT ok((SELECT a3.audit_time > a2.audit_time
    FROM partman.partman_audit a2
    JOIN partman_audit_test_ids i2 ON i2.audit_id = a2.audit_id AND i2.label = 'timestamp_2'
    JOIN partman_audit_test_ids i3 ON i3.label = 'timestamp_3'
    JOIN partman.partman_audit a3 ON a3.audit_id = i3.audit_id),
    'Timestamp: third operation has a later actual timestamp');
SELECT ok((SELECT max(a.audit_time) - min(a.audit_time) >= interval '0.18 seconds'
    FROM partman.partman_audit a
    JOIN partman_audit_test_ids i ON i.audit_id = a.audit_id
    WHERE i.label LIKE 'timestamp_%'),
    'Timestamp: delays occur between recorded operation times');

-- Message handling: quotes, backslashes, newlines, Unicode, and SQL-looking text must
-- survive quoting unchanged and must be treated only as values, never as executable SQL.
DO $$
DECLARE
    v_audit_id bigint;
    v_message text;
    v_messages text[] := ARRAY[
        'single '' quote',
        'double " quote',
        E'back\\slash',
        E'line one\nline two',
        'Unicode Привет 世界',
        'SQL ''); DROP TABLE partman.partman_audit; --'
    ];
    v_part_tables text[] := ARRAY[
        'public.single''table',
        'public."double""table"',
        E'public.back\\slash',
        E'public.line\nbreak',
        'public.表',
        'public.table''; DROP TABLE partman.partman_audit; --'
    ];
BEGIN
    FOR i IN 1..array_length(v_messages, 1) LOOP
        v_message := current_setting('partman.audit_test_id') || ':message_' || i || ':' || v_messages[i];
        v_audit_id := partman.partman_add_audit(v_message, v_part_tables[i]);
        INSERT INTO partman_audit_test_ids
        VALUES ('message_' || i, v_audit_id, v_message, v_part_tables[i]);
    END LOOP;
END
$$;
SELECT is((SELECT count(*) FROM partman_audit_test_ids WHERE label LIKE 'message_%'), 6::bigint,
    'Messages: all special-character records created');
SELECT ok(NOT EXISTS (
    SELECT 1
    FROM partman_audit_test_ids i
    JOIN partman.partman_audit a ON a.audit_id = i.audit_id
    WHERE i.label LIKE 'message_%' AND a.message IS DISTINCT FROM i.expected_message),
    'Messages: quotes, backslashes, newlines, Unicode and SQL text preserved');
SELECT ok(NOT EXISTS (
    SELECT 1
    FROM partman_audit_test_ids i
    JOIN partman.partman_audit a ON a.audit_id = i.audit_id
    WHERE i.label LIKE 'message_%' AND a.part_table IS DISTINCT FROM i.expected_part_table),
    'Messages: descriptive table names preserved exactly');
SELECT ok(to_regclass('partman.partman_audit') IS NOT NULL,
    'Messages: SQL-looking input did not affect the audit table');

-- Uncommitted table name: p_part_table is descriptive text, so logging must succeed
-- even when the named table exists only in the caller's uncommitted transaction.
BEGIN;
CREATE TABLE public.partman_audit_uncommitted_test (id integer) DISTRIBUTED BY (id);
SELECT partman.partman_add_audit(:'test_id' || ':uncommitted_table',
    'public.partman_audit_uncommitted_test') AS audit_id \gset
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES (
    'uncommitted_table', :audit_id, :'test_id' || ':uncommitted_table',
    'public.partman_audit_uncommitted_test');
SELECT ok(to_regclass('public.partman_audit_uncommitted_test') IS NULL,
    'Uncommitted table: table creation rolled back');
SELECT is((SELECT part_table FROM partman.partman_audit WHERE audit_id = :audit_id),
    'public.partman_audit_uncommitted_test',
    'Uncommitted table: descriptive name survives in audit record');

-- Connection failure: an unreachable coordinator port must raise an error without an
-- audit record, transactional fallback, or leaked connection; later calls use the reset configuration.
SELECT set_config('pg_partman.audit_conninfo', 'host=/tmp port=1 connect_timeout=1', false);
DO $$
DECLARE
    v_failed boolean := false;
BEGIN
    BEGIN
        PERFORM partman.partman_add_audit(current_setting('partman.audit_test_id') || ':connection_failure');
    EXCEPTION WHEN OTHERS THEN
        v_failed := true;
    END;
    IF v_failed THEN
        INSERT INTO partman_audit_test_ids VALUES ('connection_failure', NULL, NULL, NULL);
    END IF;
END
$$;
RESET pg_partman.audit_conninfo;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_ids WHERE label = 'connection_failure'),
    'Connection failure: error is reported to the caller');
SELECT is((SELECT count(*) FROM partman.partman_audit
    WHERE message = :'test_id' || ':connection_failure'), 0::bigint,
    'Connection failure: no audit record or fallback transactional insert');
SELECT ok(coalesce(array_length(dblink.dblink_get_connections(), 1), 0) = 0,
    'Connection failure: no named dblink connections leaked');
SELECT ok(coalesce(array_length(dblink.dblink_get_connections(), 1), 0) = 0,
    'Success and failure: one-shot connections are released');

-- Coordinator guard: forcing execution on every segment must fail before any segment
-- establishes an independent dblink connection or writes an audit record.
CREATE FUNCTION pg_temp.partman_audit_segment_probe() RETURNS SETOF bigint
    LANGUAGE sql
    EXECUTE ON ALL SEGMENTS
    AS $$ SELECT partman.partman_add_audit(current_setting('partman.audit_test_id') || ':segment') $$;
DO $$
DECLARE
    v_failed boolean := false;
BEGIN
    BEGIN
        PERFORM * FROM pg_temp.partman_audit_segment_probe();
    EXCEPTION WHEN OTHERS THEN
        v_failed := true;
    END;
    IF v_failed THEN
        INSERT INTO partman_audit_test_ids VALUES ('segment_failure', NULL, NULL, NULL);
    END IF;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_ids WHERE label = 'segment_failure'),
    'Coordinator guard: segment execution is rejected');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE message = :'test_id' || ':segment'),
    0::bigint, 'Coordinator guard: segments create no autonomous connections or records');

-- Cleanup: autonomous records survive rollback, so remove exactly the IDs tracked by
-- this test and verify that none of its audit records remain.
DELETE FROM partman.partman_audit
WHERE audit_id IN (SELECT audit_id FROM partman_audit_test_ids WHERE audit_id IS NOT NULL);
SELECT is((SELECT count(*) FROM partman.partman_audit a
    JOIN partman_audit_test_ids i ON i.audit_id = a.audit_id), 0::bigint,
    'Cleanup: only test-created audit IDs were removed');

SELECT * FROM finish();
