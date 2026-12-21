-- pg_partman in partman, dblink in dblink, pgTAP in public; BGW disabled.
-- Run via pg_prove/psql in autocommit mode. Audit records commit independently.
-- Use a fresh test database; the test removes only the audit and step IDs it creates.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT plan(48);

SELECT 'partman_add_audit_step_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
SELECT set_config('partman.audit_test_id', :'test_id', false);

CREATE TEMP TABLE partman_audit_test_ids (
    label text
    , audit_id bigint
    , step_id bigint
    , expected_message text
) DISTRIBUTED BY (label);
CREATE TEMP TABLE partman_audit_test_data (id integer) DISTRIBUTED BY (id);
CREATE TEMP TABLE partman_audit_test_errors (
    label text
    , error_message text
) DISTRIBUTED BY (label);

-- Basic operation: the returned ID identifies one PENDING step with the supplied
-- parent and message, an actual timestamp, and no changes to its parent audit.
SELECT partman.partman_add_audit(:'test_id' || ':basic_parent') AS basic_audit \gset
SELECT set_config('partman.audit_test_basic_id', CAST(:basic_audit AS text), false);
INSERT INTO partman_audit_test_ids VALUES ('basic_parent', :basic_audit, NULL, NULL);
CREATE TEMP TABLE partman_audit_test_parent_before AS
SELECT * FROM partman.partman_audit WHERE audit_id = :basic_audit
DISTRIBUTED BY (audit_id);
SELECT partman.partman_add_audit_step(:basic_audit, :'test_id' || ':basic_step') AS basic_step \gset
INSERT INTO partman_audit_test_ids
VALUES ('basic_step', :basic_audit, :basic_step, :'test_id' || ':basic_step');
SELECT ok(:basic_step > 0, 'Basic: generated step_id returned');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE step_id = :basic_step),
    1::bigint, 'Basic: returned ID identifies exactly one inserted record');
SELECT is((SELECT audit_id FROM partman.partman_audit_step WHERE step_id = :basic_step),
    CAST(:basic_audit AS bigint), 'Basic: audit_id references the correct parent');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :basic_step),
    :'test_id' || ':basic_step', 'Basic: message preserved');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :basic_step),
    'PENDING', 'Basic: status is PENDING');
SELECT ok((SELECT step_time IS NOT NULL FROM partman.partman_audit_step WHERE step_id = :basic_step),
    'Basic: step_time populated');
SELECT ok((SELECT count(*) = 1
    FROM partman.partman_audit a
    JOIN partman_audit_test_parent_before b ON b.audit_id = a.audit_id
    WHERE a.audit_id = :basic_audit
        AND a.audit_time = b.audit_time
        AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message
        AND a.status IS NOT DISTINCT FROM b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time),
    'Basic: parent audit remains unchanged');

-- Multiple steps: every call returns a new ID and leaves the earlier steps intact.
SELECT partman.partman_add_audit(:'test_id' || ':multiple_parent') AS multiple_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('multiple_parent', :multiple_audit, NULL, NULL);
SELECT set_config('partman.audit_test_multiple_id', CAST(:multiple_audit AS text), false);
DO $$
DECLARE
    v_audit_id bigint := current_setting('partman.audit_test_multiple_id')::bigint;
    v_step_id bigint;
    v_message text;
BEGIN
    FOR i IN 1..3 LOOP
        v_message := current_setting('partman.audit_test_id') || ':multiple_' || i;
        v_step_id := partman.partman_add_audit_step(v_audit_id, v_message);
        INSERT INTO partman_audit_test_ids
        VALUES ('multiple_' || i, v_audit_id, v_step_id, v_message);
    END LOOP;
END
$$;
SELECT is((SELECT count(*) FROM partman_audit_test_ids
    WHERE label LIKE 'multiple\_%' AND step_id IS NOT NULL), 3::bigint,
    'Multiple steps: three steps created');
SELECT is((SELECT count(DISTINCT step_id) FROM partman_audit_test_ids WHERE label LIKE 'multiple\_%'),
    3::bigint, 'Multiple steps: all step identifiers are unique');
SELECT is((SELECT count(*) FROM partman.partman_audit_step s
    JOIN partman_audit_test_ids i ON i.step_id = s.step_id
    WHERE i.label LIKE 'multiple\_%' AND s.audit_id = :multiple_audit),
    3::bigint, 'Multiple steps: all steps reference the correct audit');
SELECT ok(NOT EXISTS (
    SELECT 1 FROM partman_audit_test_ids i
    JOIN partman.partman_audit_step s ON s.step_id = i.step_id
    WHERE i.label LIKE 'multiple\_%' AND s.message IS DISTINCT FROM i.expected_message),
    'Multiple steps: messages preserved');
SELECT ok((SELECT message = :'test_id' || ':basic_step' AND status = 'PENDING' AND audit_id = :basic_audit
    FROM partman.partman_audit_step WHERE step_id = :basic_step),
    'Multiple steps: previously created step remains unchanged');

-- Multiple audits: interleaved calls must retain their respective parent associations.
SELECT partman.partman_add_audit(:'test_id' || ':interleaved_parent_a') AS interleaved_audit_a \gset
SELECT partman.partman_add_audit(:'test_id' || ':interleaved_parent_b') AS interleaved_audit_b \gset
INSERT INTO partman_audit_test_ids VALUES ('interleaved_parent_a', :interleaved_audit_a, NULL, NULL);
INSERT INTO partman_audit_test_ids VALUES ('interleaved_parent_b', :interleaved_audit_b, NULL, NULL);
SELECT set_config('partman.audit_test_interleaved_a', CAST(:interleaved_audit_a AS text), false);
SELECT set_config('partman.audit_test_interleaved_b', CAST(:interleaved_audit_b AS text), false);
DO $$
DECLARE
    v_audits bigint[] := ARRAY[
        current_setting('partman.audit_test_interleaved_a')::bigint,
        current_setting('partman.audit_test_interleaved_b')::bigint,
        current_setting('partman.audit_test_interleaved_a')::bigint,
        current_setting('partman.audit_test_interleaved_b')::bigint
    ];
    v_step_id bigint;
    v_message text;
BEGIN
    FOR i IN 1..4 LOOP
        v_message := current_setting('partman.audit_test_id') || ':interleaved_' || i;
        v_step_id := partman.partman_add_audit_step(v_audits[i], v_message);
        INSERT INTO partman_audit_test_ids
        VALUES ('interleaved_' || i, v_audits[i], v_step_id, v_message);
    END LOOP;
END
$$;
SELECT is((SELECT count(*) FROM partman_audit_test_ids WHERE label LIKE 'interleaved\_%'
    AND step_id IS NOT NULL), 4::bigint, 'Multiple audits: four interleaved steps created');
SELECT ok(NOT EXISTS (
    SELECT 1 FROM partman_audit_test_ids i
    JOIN partman.partman_audit_step s ON s.step_id = i.step_id
    WHERE i.label LIKE 'interleaved\_%' AND s.audit_id IS DISTINCT FROM i.audit_id),
    'Multiple audits: every step has the correct parent');
SELECT is((SELECT count(DISTINCT step_id) FROM partman_audit_test_ids
    WHERE label LIKE 'interleaved\_%'), 4::bigint, 'Multiple audits: step identifiers are unique');
SELECT ok(NOT EXISTS (
    SELECT 1 FROM partman_audit_test_ids i
    JOIN partman.partman_audit_step s ON s.step_id = i.step_id
    WHERE i.label LIKE 'interleaved\_%' AND s.message IS DISTINCT FROM i.expected_message),
    'Multiple audits: interleaved messages preserved');

-- Caller rollback: both autonomous records survive while the ordinary insert rolls back.
BEGIN;
INSERT INTO partman_audit_test_data VALUES (1);
SELECT partman.partman_add_audit(:'test_id' || ':rollback_parent') AS rollback_audit \gset
SELECT partman.partman_add_audit_step(:rollback_audit, :'test_id' || ':rollback_1') AS rollback_step_1 \gset
SELECT partman.partman_add_audit_step(:rollback_audit, :'test_id' || ':rollback_2') AS rollback_step_2 \gset
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES ('rollback_parent', :rollback_audit, NULL, NULL);
INSERT INTO partman_audit_test_ids
VALUES ('rollback_1', :rollback_audit, :rollback_step_1, :'test_id' || ':rollback_1');
INSERT INTO partman_audit_test_ids
VALUES ('rollback_2', :rollback_audit, :rollback_step_2, :'test_id' || ':rollback_2');
SELECT is((SELECT count(*) FROM partman_audit_test_data), 0::bigint,
    'Rollback: caller data modification rolled back');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :rollback_audit), 1::bigint,
    'Rollback: parent audit survives');
SELECT is((SELECT count(*) FROM partman.partman_audit_step
    WHERE step_id IN (:rollback_step_1, :rollback_step_2)), 2::bigint,
    'Rollback: all audit steps survive');
SELECT is((SELECT count(*) FROM partman.partman_audit_step
    WHERE step_id IN (:rollback_step_1, :rollback_step_2) AND audit_id = :rollback_audit),
    2::bigint, 'Rollback: parent-child relationships preserved');

-- Subtransaction rollback: a caught exception cannot remove either autonomous record,
-- and the parent ID remains usable for another autonomous step.
DO $$
DECLARE
    v_audit_id bigint;
    v_step_id bigint;
    v_message text;
BEGIN
    BEGIN
        v_audit_id := partman.partman_add_audit(current_setting('partman.audit_test_id') || ':subtransaction_parent');
        v_message := current_setting('partman.audit_test_id') || ':subtransaction_1';
        v_step_id := partman.partman_add_audit_step(v_audit_id, v_message);
        RAISE EXCEPTION 'deliberate subtransaction rollback';
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_ids VALUES ('subtransaction_parent', v_audit_id, NULL, NULL);
        INSERT INTO partman_audit_test_ids VALUES ('subtransaction_1', v_audit_id, v_step_id, v_message);
    END;
    v_message := current_setting('partman.audit_test_id') || ':subtransaction_2';
    v_step_id := partman.partman_add_audit_step(v_audit_id, v_message);
    INSERT INTO partman_audit_test_ids VALUES ('subtransaction_2', v_audit_id, v_step_id, v_message);
END
$$;
SELECT is((SELECT count(*) FROM partman.partman_audit a
    JOIN partman_audit_test_ids i ON i.audit_id = a.audit_id
    WHERE i.label = 'subtransaction_parent'), 1::bigint,
    'Subtransaction: parent audit survives caught exception');
SELECT is((SELECT count(*) FROM partman.partman_audit_step s
    JOIN partman_audit_test_ids i ON i.step_id = s.step_id
    WHERE i.label LIKE 'subtransaction\_%'), 2::bigint,
    'Subtransaction: both steps are available');
SELECT is((SELECT count(*) FROM partman.partman_audit_step s
    JOIN partman_audit_test_ids i ON i.step_id = s.step_id
    WHERE i.label LIKE 'subtransaction\_%' AND s.audit_id = i.audit_id), 2::bigint,
    'Subtransaction: both steps retain the same parent');
SELECT is((SELECT count(DISTINCT step_id) FROM partman_audit_test_ids
    WHERE label LIKE 'subtransaction\_%'), 2::bigint,
    'Subtransaction: later autonomous call returns a new ID');
SELECT ok(NOT EXISTS (
    SELECT 1 FROM partman_audit_test_ids i
    JOIN partman.partman_audit_step s ON s.step_id = i.step_id
    WHERE i.label LIKE 'subtransaction\_%' AND s.message IS DISTINCT FROM i.expected_message),
    'Subtransaction: both messages preserved');

-- Cross-session visibility: another session sees both committed records before and
-- after the creating transaction rolls back.
BEGIN;
SELECT partman.partman_add_audit(:'test_id' || ':visibility_parent') AS visibility_audit \gset
SELECT partman.partman_add_audit_step(:visibility_audit, :'test_id' || ':visibility_step') AS visibility_step \gset
SELECT parent_message AS visible_parent_message, step_message AS visible_step_message
FROM dblink.dblink(
    partman._partman_audit_conninfo(),
    format('SELECT a.message, s.message FROM partman.partman_audit a
        JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id
        WHERE a.audit_id = %s AND s.step_id = %s', :visibility_audit, :visibility_step),
    true
) AS t (parent_message text, step_message text) \gset
SELECT is(:'visible_parent_message', :'test_id' || ':visibility_parent',
    'Visibility: second session sees parent before caller rollback');
SELECT is(:'visible_step_message', :'test_id' || ':visibility_step',
    'Visibility: second session sees step before caller rollback');
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES ('visibility_parent', :visibility_audit, NULL, NULL);
INSERT INTO partman_audit_test_ids
VALUES ('visibility_step', :visibility_audit, :visibility_step, :'test_id' || ':visibility_step');
SELECT visible_count AS visible_after_rollback FROM dblink.dblink(
    partman._partman_audit_conninfo(),
    format('SELECT count(*) FROM partman.partman_audit a
        JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id
        WHERE a.audit_id = %s AND s.step_id = %s', :visibility_audit, :visibility_step),
    true
) AS t (visible_count bigint) \gset
SELECT is(CAST(:visible_after_rollback AS bigint), 1::bigint,
    'Visibility: parent and step remain visible after caller rollback');

-- Timestamp correctness: calls in one transaction and PL/pgSQL invocation use actual
-- operation time rather than transaction or statement time.
BEGIN;
DO $$
DECLARE
    v_audit_id bigint;
    v_step_id bigint;
    v_message text;
BEGIN
    v_audit_id := partman.partman_add_audit(current_setting('partman.audit_test_id') || ':timestamp_parent');
    INSERT INTO partman_audit_test_ids VALUES ('timestamp_parent', v_audit_id, NULL, NULL);
    FOR i IN 1..3 LOOP
        v_message := current_setting('partman.audit_test_id') || ':timestamp_' || i;
        v_step_id := partman.partman_add_audit_step(v_audit_id, v_message);
        INSERT INTO partman_audit_test_ids
        VALUES ('timestamp_' || i, v_audit_id, v_step_id, v_message);
        IF i < 3 THEN
            PERFORM pg_sleep(0.1);
        END IF;
    END LOOP;
END
$$;
COMMIT;
SELECT is((SELECT count(*) FROM partman_audit_test_ids WHERE label LIKE 'timestamp\_%'
    AND step_id IS NOT NULL), 3::bigint,
    'Timestamp: three steps created in one transaction and function invocation');
SELECT ok((SELECT s2.step_time > s1.step_time
    FROM partman.partman_audit_step s1
    JOIN partman_audit_test_ids i1 ON i1.step_id = s1.step_id AND i1.label = 'timestamp_1'
    JOIN partman_audit_test_ids i2 ON i2.label = 'timestamp_2'
    JOIN partman.partman_audit_step s2 ON s2.step_id = i2.step_id),
    'Timestamp: second operation has a later actual timestamp');
SELECT ok((SELECT s3.step_time > s2.step_time
    FROM partman.partman_audit_step s2
    JOIN partman_audit_test_ids i2 ON i2.step_id = s2.step_id AND i2.label = 'timestamp_2'
    JOIN partman_audit_test_ids i3 ON i3.label = 'timestamp_3'
    JOIN partman.partman_audit_step s3 ON s3.step_id = i3.step_id),
    'Timestamp: third operation has a later actual timestamp');
SELECT ok((SELECT max(s.step_time) - min(s.step_time) >= interval '0.18 seconds'
    FROM partman.partman_audit_step s
    JOIN partman_audit_test_ids i ON i.step_id = s.step_id
    WHERE i.label LIKE 'timestamp\_%'),
    'Timestamp: delays occur between recorded operation times');

-- Invalid arguments: NULL and nonexistent parents fail without creating orphan steps;
-- a NULL message is valid and remains NULL.
DO $$
BEGIN
    BEGIN
        PERFORM partman.partman_add_audit_step(NULL, current_setting('partman.audit_test_id') || ':null_parent');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('null_parent', SQLERRM);
    END;
    BEGIN
        PERFORM partman.partman_add_audit_step(-1, current_setting('partman.audit_test_id') || ':missing_parent');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('missing_parent', SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'null_parent'),
    'Invalid arguments: NULL audit ID raises an error');
SELECT ok((SELECT error_message LIKE '%non-NULL audit_id%'
    FROM partman_audit_test_errors WHERE label = 'null_parent'),
    'Invalid arguments: NULL audit ID reports the validation error');
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'missing_parent'),
    'Invalid arguments: nonexistent parent raises an error');
SELECT is((SELECT count(*) FROM partman.partman_audit_step
    WHERE message IN (:'test_id' || ':null_parent', :'test_id' || ':missing_parent')),
    0::bigint, 'Invalid arguments: invalid parents produce no orphan records');
SELECT partman.partman_add_audit(:'test_id' || ':null_message_parent') AS null_message_audit \gset
SELECT partman.partman_add_audit_step(:null_message_audit, NULL) AS null_message_step \gset
INSERT INTO partman_audit_test_ids VALUES ('null_message_parent', :null_message_audit, NULL, NULL);
INSERT INTO partman_audit_test_ids VALUES ('null_message_step', :null_message_audit, :null_message_step, NULL);
SELECT ok((SELECT message IS NULL FROM partman.partman_audit_step WHERE step_id = :null_message_step),
    'Invalid arguments: NULL message is stored as NULL');

-- Connection failure: report the error, create no fallback record, and release one-shot
-- connections so that subsequent calls can use the reset configuration.
SELECT set_config('pg_partman.audit_conninfo', 'host=/tmp port=1 connect_timeout=1', false);
DO $$
BEGIN
    BEGIN
        PERFORM partman.partman_add_audit_step(current_setting('partman.audit_test_basic_id')::bigint,
            current_setting('partman.audit_test_id') || ':connection_failure');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('connection_failure', SQLERRM);
    END;
END
$$;
RESET pg_partman.audit_conninfo;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'connection_failure'),
    'Connection failure: error is reported to the caller');
SELECT is((SELECT count(*) FROM partman.partman_audit_step
    WHERE message = :'test_id' || ':connection_failure'), 0::bigint,
    'Connection failure: no step record or fallback transactional insert');
SELECT ok(coalesce(array_length(dblink.dblink_get_connections(), 1), 0) = 0,
    'Connection failure: no named dblink connections leaked');

-- Coordinator guard: forced segment execution fails before creating an autonomous step.
CREATE FUNCTION pg_temp.partman_audit_step_segment_probe() RETURNS SETOF bigint
    LANGUAGE sql
    EXECUTE ON ALL SEGMENTS
    AS $$ SELECT partman.partman_add_audit_step(current_setting('partman.audit_test_basic_id')::bigint,
        current_setting('partman.audit_test_id') || ':segment') $$;
DO $$
BEGIN
    BEGIN
        PERFORM * FROM pg_temp.partman_audit_step_segment_probe();
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('segment_failure', SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'segment_failure'),
    'Coordinator guard: segment execution is rejected');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE message = :'test_id' || ':segment'),
    0::bigint, 'Coordinator guard: segments create no autonomous steps');

-- Message handling: quotes, backslashes, newlines, Unicode, and SQL-looking text must
-- survive remote quoting unchanged and must be treated only as values.
SELECT partman.partman_add_audit(:'test_id' || ':message_parent') AS message_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('message_parent', :message_audit, NULL, NULL);
SELECT set_config('partman.audit_test_message_id', CAST(:message_audit AS text), false);
DO $$
DECLARE
    v_audit_id bigint := current_setting('partman.audit_test_message_id')::bigint;
    v_step_id bigint;
    v_message text;
    v_messages text[] := ARRAY[
        'single '' quote',
        'double " quote',
        E'back\\slash',
        E'line one\nline two',
        'Unicode Привет 世界',
        'SQL ''); DROP TABLE partman.partman_audit_step; --'
    ];
BEGIN
    FOR i IN 1..array_length(v_messages, 1) LOOP
        v_message := current_setting('partman.audit_test_id') || ':message_' || i || ':' || v_messages[i];
        v_step_id := partman.partman_add_audit_step(v_audit_id, v_message);
        INSERT INTO partman_audit_test_ids
        VALUES ('message_' || i, v_audit_id, v_step_id, v_message);
    END LOOP;
END
$$;
SELECT is((SELECT count(*) FROM partman_audit_test_ids WHERE label LIKE 'message\_%'
    AND step_id IS NOT NULL), 6::bigint, 'Messages: all special-character steps created');
SELECT ok(NOT EXISTS (
    SELECT 1 FROM partman_audit_test_ids i
    JOIN partman.partman_audit_step s ON s.step_id = i.step_id
    WHERE i.label LIKE 'message\_%' AND s.message IS DISTINCT FROM i.expected_message),
    'Messages: quotes, backslashes, newlines, Unicode and SQL text preserved');
SELECT ok(to_regclass('partman.partman_audit_step') IS NOT NULL,
    'Messages: SQL-looking input did not affect the audit step table');

-- Cleanup: autonomous records survive rollback, so remove exactly the step IDs first,
-- then exactly the parent audit IDs tracked by this test.
DELETE FROM partman.partman_audit_step
WHERE step_id IN (SELECT step_id FROM partman_audit_test_ids WHERE step_id IS NOT NULL);
DELETE FROM partman.partman_audit
WHERE audit_id IN (SELECT audit_id FROM partman_audit_test_ids WHERE audit_id IS NOT NULL);
SELECT is((SELECT count(*) FROM partman.partman_audit_step s
    JOIN partman_audit_test_ids i ON i.step_id = s.step_id), 0::bigint,
    'Cleanup: all test-created step IDs were removed');
SELECT is((SELECT count(*) FROM partman.partman_audit a
    JOIN partman_audit_test_ids i ON i.audit_id = a.audit_id), 0::bigint,
    'Cleanup: all test-created audit IDs were removed');
SELECT ok(coalesce(array_length(dblink.dblink_get_connections(), 1), 0) = 0,
    'Success and failure: no named connections remain');

SELECT * FROM finish();
