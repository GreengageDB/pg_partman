-- pg_partman in partman, dblink in dblink, pgTAP in public; BGW disabled.
-- Run via pg_prove/psql in autocommit mode. Audit records commit independently.
-- Use a fresh test database; the test removes only the audit and step IDs it creates.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT plan(64);

SELECT 'partman_update_audit_step_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
SELECT set_config('partman.audit_test_id', :'test_id', false);

CREATE TEMP TABLE partman_audit_test_ids (
    label text
    , audit_id bigint
    , step_id bigint
) DISTRIBUTED BY (label);
CREATE TEMP TABLE partman_audit_test_data (id integer) DISTRIBUTED BY (id);
CREATE TEMP TABLE partman_audit_test_errors (
    label text
    , sqlstate text
    , error_message text
) DISTRIBUTED BY (label);
CREATE TEMP TABLE partman_audit_test_parents (
    label text
    , audit_id bigint
    , audit_time timestamptz
    , part_table text
    , message text
    , status text
    , end_time timestamptz
) DISTRIBUTED BY (label);
CREATE TEMP TABLE partman_audit_test_before (
    label text
    , step_id bigint
    , audit_id bigint
    , message text
    , status text
    , step_time timestamptz
) DISTRIBUTED BY (label);

-- Basic operation: one existing step changes atomically without changing its identity,
-- parent relationship, parent audit, or the number of steps.
SELECT partman.partman_add_audit(:'test_id' || ':basic_parent') AS basic_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('basic_parent', :basic_audit, NULL);
INSERT INTO partman_audit_test_parents
SELECT 'basic_parent', a.* FROM partman.partman_audit a WHERE a.audit_id = :basic_audit;
SELECT partman.partman_add_audit_step(:basic_audit, :'test_id' || ':before') AS basic_step \gset
INSERT INTO partman_audit_test_ids VALUES ('basic_step', :basic_audit, :basic_step);
CREATE TEMP TABLE partman_audit_test_basic_before AS
SELECT step_time FROM partman.partman_audit_step WHERE step_id = :basic_step
DISTRIBUTED BY (step_time);
SELECT pg_sleep(0.05);
SELECT partman.partman_update_audit_step(:basic_step, 'OK', :'test_id' || ':after');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :basic_step),
    'OK', 'Basic: status updated');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :basic_step),
    :'test_id' || ':after', 'Basic: message updated');
SELECT ok((SELECT s.step_time > b.step_time FROM partman.partman_audit_step s
    CROSS JOIN partman_audit_test_basic_before b WHERE s.step_id = :basic_step),
    'Basic: step_time uses the actual update time');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE step_id = :basic_step),
    1::bigint, 'Basic: step_id remains unchanged and no new step is created');
SELECT is((SELECT audit_id FROM partman.partman_audit_step WHERE step_id = :basic_step),
    CAST(:basic_audit AS bigint), 'Basic: audit_id remains unchanged');
SELECT ok((SELECT count(*) = 1 FROM partman.partman_audit a
    JOIN partman_audit_test_parents b USING (audit_id)
    WHERE b.label = 'basic_parent'
        AND a.audit_time = b.audit_time
        AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message
        AND a.status IS NOT DISTINCT FROM b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time),
    'Basic: parent audit remains unchanged');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :basic_audit),
    1::bigint, 'Basic: parent still has exactly one step');

-- Repeated updates replace the previous values in the same record.
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'basic_step');
    v_statuses text[] := ARRAY['WARNING', 'NOTICE', 'CRITICAL'];
BEGIN
    FOR i IN 1..array_length(v_statuses, 1) LOOP
        PERFORM partman.partman_update_audit_step(v_step_id, v_statuses[i],
            current_setting('partman.audit_test_id') || ':repeated_' || i);
    END LOOP;
END
$$;
SELECT is((SELECT status || ':' || message FROM partman.partman_audit_step WHERE step_id = :basic_step),
    'CRITICAL:' || :'test_id' || ':repeated_3', 'Repeated: latest status and message replace earlier values');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE step_id = :basic_step),
    1::bigint, 'Repeated: updates never create additional step records');

-- Isolation: unrelated steps and both parent audits retain every original column.
SELECT partman.partman_add_audit(:'test_id' || ':isolation_parent_a') AS isolation_audit_a \gset
SELECT partman.partman_add_audit(:'test_id' || ':isolation_parent_b') AS isolation_audit_b \gset
INSERT INTO partman_audit_test_ids VALUES ('isolation_parent_a', :isolation_audit_a, NULL);
INSERT INTO partman_audit_test_ids VALUES ('isolation_parent_b', :isolation_audit_b, NULL);
INSERT INTO partman_audit_test_parents
SELECT 'isolation_parent_a', a.* FROM partman.partman_audit a WHERE a.audit_id = :isolation_audit_a;
INSERT INTO partman_audit_test_parents
SELECT 'isolation_parent_b', a.* FROM partman.partman_audit a WHERE a.audit_id = :isolation_audit_b;
SELECT partman.partman_add_audit_step(:isolation_audit_a, 'isolation_a1') AS isolation_step_a1 \gset
SELECT partman.partman_add_audit_step(:isolation_audit_a, 'isolation_a2') AS isolation_step_a2 \gset
SELECT partman.partman_add_audit_step(:isolation_audit_b, 'isolation_b1') AS isolation_step_b1 \gset
INSERT INTO partman_audit_test_ids VALUES ('isolation_a1', :isolation_audit_a, :isolation_step_a1);
INSERT INTO partman_audit_test_ids VALUES ('isolation_a2', :isolation_audit_a, :isolation_step_a2);
INSERT INTO partman_audit_test_ids VALUES ('isolation_b1', :isolation_audit_b, :isolation_step_b1);
INSERT INTO partman_audit_test_before
SELECT 'isolation', s.* FROM partman.partman_audit_step s
WHERE s.step_id IN (:isolation_step_a1, :isolation_step_a2, :isolation_step_b1);
SELECT partman.partman_update_audit_step(:isolation_step_a2, 'OK', 'isolation_a2_updated');
SELECT ok((SELECT status = 'OK' AND message = 'isolation_a2_updated'
    FROM partman.partman_audit_step WHERE step_id = :isolation_step_a2),
    'Isolation: selected step updated');
SELECT ok((SELECT count(*) = 2 FROM partman.partman_audit_step s
    JOIN partman_audit_test_before b ON b.step_id = s.step_id
    WHERE b.label = 'isolation' AND s.step_id IN (:isolation_step_a1, :isolation_step_b1)
        AND s.audit_id = b.audit_id
        AND s.message IS NOT DISTINCT FROM b.message
        AND s.status IS NOT DISTINCT FROM b.status
        AND s.step_time = b.step_time),
    'Isolation: other steps in both audits remain completely unchanged');
SELECT ok((SELECT count(*) = 2 FROM partman.partman_audit a
    JOIN partman_audit_test_parents b USING (audit_id)
    WHERE b.label LIKE 'isolation_parent\_%'
        AND a.audit_time = b.audit_time
        AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message
        AND a.status IS NOT DISTINCT FROM b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time),
    'Isolation: both parent audits remain unchanged');
SELECT is((SELECT count(*) FROM partman.partman_audit_step
    WHERE step_id IN (:isolation_step_a1, :isolation_step_a2, :isolation_step_b1)),
    3::bigint, 'Isolation: no records added or removed');

-- Caller rollback: the autonomous update survives while the ordinary insert rolls back.
SELECT partman.partman_add_audit(:'test_id' || ':rollback_parent') AS rollback_audit \gset
SELECT partman.partman_add_audit_step(:rollback_audit, 'rollback_before') AS rollback_step \gset
INSERT INTO partman_audit_test_ids VALUES ('rollback_parent', :rollback_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('rollback_step', :rollback_audit, :rollback_step);
BEGIN;
INSERT INTO partman_audit_test_data VALUES (1);
SELECT partman.partman_update_audit_step(:rollback_step, 'OK', 'rollback_after');
ROLLBACK;
SELECT is((SELECT count(*) FROM partman_audit_test_data), 0::bigint,
    'Rollback: ordinary data modification rolled back');
SELECT ok((SELECT status = 'OK' AND message = 'rollback_after'
    FROM partman.partman_audit_step WHERE step_id = :rollback_step),
    'Rollback: updated status and message survive');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :rollback_audit),
    1::bigint, 'Rollback: parent audit remains');
SELECT is((SELECT count(*) FROM partman.partman_audit_step
    WHERE step_id = :rollback_step AND audit_id = :rollback_audit),
    1::bigint, 'Rollback: original step and parent relationship remain');

-- Complete workflow: all three autonomous calls work inside one uncommitted transaction.
BEGIN;
SELECT partman.partman_add_audit(:'test_id' || ':workflow_parent') AS workflow_audit \gset
SELECT partman.partman_add_audit_step(:workflow_audit, 'workflow_before') AS workflow_step \gset
SELECT partman.partman_update_audit_step(:workflow_step, 'OK', 'workflow_after');
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES ('workflow_parent', :workflow_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('workflow_step', :workflow_audit, :workflow_step);
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :workflow_audit),
    1::bigint, 'Workflow: audit created in the rolled-back transaction survives');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE step_id = :workflow_step),
    1::bigint, 'Workflow: step created in the rolled-back transaction survives');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :workflow_step),
    'OK', 'Workflow: latest status survives caller rollback');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :workflow_step),
    'workflow_after', 'Workflow: latest message survives caller rollback');
SELECT is((SELECT audit_id FROM partman.partman_audit_step WHERE step_id = :workflow_step),
    CAST(:workflow_audit AS bigint), 'Workflow: autonomous records retain their relationship');

-- Exception handling: update with SQLERRM, rethrow, and verify the original SQLSTATE and
-- diagnostic message reach the outer caller while the CRITICAL update remains committed.
SELECT partman.partman_add_audit(:'test_id' || ':exception_parent') AS exception_audit \gset
SELECT partman.partman_add_audit_step(:exception_audit, 'exception_before') AS exception_step \gset
INSERT INTO partman_audit_test_ids VALUES ('exception_parent', :exception_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('exception_step', :exception_audit, :exception_step);
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'exception_step');
    v_state text;
    v_message text;
BEGIN
    BEGIN
        BEGIN
            PERFORM 1 / 0;
        EXCEPTION WHEN OTHERS THEN
            PERFORM partman.partman_update_audit_step(v_step_id, 'CRITICAL', SQLERRM);
            RAISE;
        END;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS
            v_state = RETURNED_SQLSTATE,
            v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors VALUES ('original_exception', v_state, v_message);
    END;
END
$$;
SELECT is((SELECT sqlstate FROM partman_audit_test_errors WHERE label = 'original_exception'),
    '22012', 'Exception: original SQLSTATE reaches the caller');
SELECT is((SELECT error_message FROM partman_audit_test_errors WHERE label = 'original_exception'),
    'division by zero', 'Exception: original error is rethrown without modification');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :exception_audit),
    1::bigint, 'Exception: audit exists after the exception subtransaction rolls back');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :exception_step),
    'CRITICAL', 'Exception: CRITICAL status survives exception propagation');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :exception_step),
    (SELECT error_message FROM partman_audit_test_errors WHERE label = 'original_exception'),
    'Exception: SQLERRM diagnostic message is preserved');

-- Subtransaction rollback: a later caught exception does not undo the autonomous update.
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'basic_step');
BEGIN
    BEGIN
        PERFORM partman.partman_update_audit_step(v_step_id, 'WARNING', 'subtransaction_after');
        RAISE EXCEPTION 'deliberate rollback after update';
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;
END
$$;
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :basic_step),
    'WARNING', 'Subtransaction: updated status survives caught exception');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :basic_step),
    'subtransaction_after', 'Subtransaction: updated message survives caught exception');

-- Cross-session visibility: a second connection sees the update before and after the
-- caller's open transaction rolls back.
SELECT partman.partman_add_audit(:'test_id' || ':visibility_parent') AS visibility_audit \gset
SELECT partman.partman_add_audit_step(:visibility_audit, 'visibility_before') AS visibility_step \gset
INSERT INTO partman_audit_test_ids VALUES ('visibility_parent', :visibility_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('visibility_step', :visibility_audit, :visibility_step);
BEGIN;
SELECT partman.partman_update_audit_step(:visibility_step, 'OK', 'visibility_after');
SELECT status AS visible_status_before, message AS visible_message_before
FROM dblink.dblink(
    partman._partman_audit_conninfo(),
    format('SELECT status, message FROM partman.partman_audit_step WHERE step_id = %s', :visibility_step),
    true
) AS t (status text, message text) \gset
SELECT is(CAST(:'visible_status_before' AS text), 'OK',
    'Visibility: second session sees status before caller rollback');
SELECT is(CAST(:'visible_message_before' AS text), 'visibility_after',
    'Visibility: second session sees message before caller rollback');
ROLLBACK;
SELECT status AS visible_status_after, message AS visible_message_after
FROM dblink.dblink(
    partman._partman_audit_conninfo(),
    format('SELECT status, message FROM partman.partman_audit_step WHERE step_id = %s', :visibility_step),
    true
) AS t (status text, message text) \gset
SELECT is(CAST(:'visible_status_after' AS text), 'OK',
    'Visibility: status remains visible after caller rollback');
SELECT is(CAST(:'visible_message_after' AS text), 'visibility_after',
    'Visibility: message remains visible after caller rollback');

-- Timestamp correctness: repeated identical updates in one transaction and PL/pgSQL
-- invocation record increasing clock_timestamp() values separated by real delays.
SELECT partman.partman_add_audit(:'test_id' || ':timestamp_parent') AS timestamp_audit \gset
SELECT partman.partman_add_audit_step(:timestamp_audit, 'timestamp_same') AS timestamp_step \gset
INSERT INTO partman_audit_test_ids VALUES ('timestamp_parent', :timestamp_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('timestamp_step', :timestamp_audit, :timestamp_step);
CREATE TEMP TABLE partman_audit_test_times (
    sequence integer
    , step_time timestamptz
) DISTRIBUTED BY (sequence);
BEGIN;
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'timestamp_step');
BEGIN
    FOR i IN 1..3 LOOP
        PERFORM partman.partman_update_audit_step(v_step_id, 'OK', 'timestamp_same');
        INSERT INTO partman_audit_test_times
        SELECT i, step_time FROM partman.partman_audit_step WHERE step_id = v_step_id;
        IF i < 3 THEN
            PERFORM pg_sleep(0.1);
        END IF;
    END LOOP;
END
$$;
COMMIT;
SELECT is((SELECT count(*) FROM partman_audit_test_times), 3::bigint,
    'Timestamp: three updates recorded in one transaction and function invocation');
SELECT ok((SELECT t2.step_time > t1.step_time FROM partman_audit_test_times t1
    JOIN partman_audit_test_times t2 ON t1.sequence = 1 AND t2.sequence = 2),
    'Timestamp: second identical update has a later actual timestamp');
SELECT ok((SELECT t3.step_time > t2.step_time FROM partman_audit_test_times t2
    JOIN partman_audit_test_times t3 ON t2.sequence = 2 AND t3.sequence = 3),
    'Timestamp: third identical update has a later actual timestamp');
SELECT ok((SELECT max(step_time) - min(step_time) >= interval '0.18 seconds'
    FROM partman_audit_test_times), 'Timestamp: delays occur between recorded update times');
SELECT ok((SELECT status = 'OK' AND message = 'timestamp_same'
    FROM partman.partman_audit_step WHERE step_id = :timestamp_step),
    'Timestamp: identical status and message remain unchanged');

-- Status compatibility: every status currently used by audit callers is stored verbatim.
SELECT partman.partman_add_audit(:'test_id' || ':status_parent') AS status_audit \gset
SELECT partman.partman_add_audit_step(:status_audit, 'status_before') AS status_step \gset
INSERT INTO partman_audit_test_ids VALUES ('status_parent', :status_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('status_step', :status_audit, :status_step);
CREATE TEMP TABLE partman_audit_test_statuses (
    status text
    , message text
) DISTRIBUTED BY (status);
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'status_step');
    v_statuses text[] := ARRAY['PENDING', 'OK', 'NOTICE', 'WARNING', 'CRITICAL'];
BEGIN
    FOR i IN 1..array_length(v_statuses, 1) LOOP
        PERFORM partman.partman_update_audit_step(v_step_id, v_statuses[i], 'message_' || v_statuses[i]);
        INSERT INTO partman_audit_test_statuses
        SELECT status, message FROM partman.partman_audit_step WHERE step_id = v_step_id;
    END LOOP;
END
$$;
SELECT ok((SELECT status = 'PENDING' AND message = 'message_PENDING'
    FROM partman_audit_test_statuses WHERE status = 'PENDING'), 'Status: PENDING preserved');
SELECT ok((SELECT status = 'OK' AND message = 'message_OK'
    FROM partman_audit_test_statuses WHERE status = 'OK'), 'Status: OK preserved');
SELECT ok((SELECT status = 'NOTICE' AND message = 'message_NOTICE'
    FROM partman_audit_test_statuses WHERE status = 'NOTICE'), 'Status: NOTICE preserved');
SELECT ok((SELECT status = 'WARNING' AND message = 'message_WARNING'
    FROM partman_audit_test_statuses WHERE status = 'WARNING'), 'Status: WARNING preserved');
SELECT ok((SELECT status = 'CRITICAL' AND message = 'message_CRITICAL'
    FROM partman_audit_test_statuses WHERE status = 'CRITICAL'), 'Status: CRITICAL preserved');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE step_id = :status_step),
    1::bigint, 'Status: all updates reuse one step record');

-- Invalid arguments: NULL and missing IDs raise errors without touching a real step.
-- NULL status and message are valid nullable values and are stored unchanged.
SELECT partman.partman_add_audit(:'test_id' || ':invalid_parent') AS invalid_audit \gset
SELECT partman.partman_add_audit_step(:invalid_audit, 'invalid_before') AS invalid_step \gset
INSERT INTO partman_audit_test_ids VALUES ('invalid_parent', :invalid_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('invalid_step', :invalid_audit, :invalid_step);
INSERT INTO partman_audit_test_before
SELECT 'invalid', s.* FROM partman.partman_audit_step s WHERE s.step_id = :invalid_step;
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'invalid_step');
BEGIN
    BEGIN
        PERFORM partman.partman_update_audit_step(NULL, 'OK', 'null_step_id');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('null_step_id', SQLSTATE, SQLERRM);
    END;
    BEGIN
        PERFORM partman.partman_update_audit_step(-1, 'OK', 'missing_step_id');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('missing_step_id', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'null_step_id'),
    'Invalid arguments: NULL step ID raises an error');
SELECT ok((SELECT error_message LIKE '%non-NULL step_id%'
    FROM partman_audit_test_errors WHERE label = 'null_step_id'),
    'Invalid arguments: NULL step ID reports the validation error');
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'missing_step_id'),
    'Invalid arguments: nonexistent step ID raises an error');
SELECT ok((SELECT error_message LIKE '%step_id -1 does not exist%'
    FROM partman_audit_test_errors WHERE label = 'missing_step_id'),
    'Invalid arguments: zero affected rows reports a missing step');
SELECT ok((SELECT s.audit_id = b.audit_id AND s.message = b.message
        AND s.status = b.status AND s.step_time = b.step_time
    FROM partman.partman_audit_step s
    JOIN partman_audit_test_before b ON b.step_id = s.step_id AND b.label = 'invalid'),
    'Invalid arguments: invalid identifiers cannot modify an unrelated step');
SELECT partman.partman_update_audit_step(:invalid_step, NULL, NULL);
SELECT ok((SELECT status IS NULL FROM partman.partman_audit_step WHERE step_id = :invalid_step),
    'Invalid arguments: NULL status is stored as NULL');
SELECT ok((SELECT message IS NULL FROM partman.partman_audit_step WHERE step_id = :invalid_step),
    'Invalid arguments: NULL message is stored as NULL');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE step_id = :invalid_step),
    1::bigint, 'Invalid arguments: NULL values update the existing step only');

-- Connection failure: propagate the connection error without changing the step or
-- leaking a named connection, then allow subsequent calls after resetting configuration.
INSERT INTO partman_audit_test_before
SELECT 'connection', s.* FROM partman.partman_audit_step s WHERE s.step_id = :invalid_step;
SELECT set_config('pg_partman.audit_conninfo', 'host=/tmp port=1 connect_timeout=1', false);
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'invalid_step');
BEGIN
    BEGIN
        PERFORM partman.partman_update_audit_step(v_step_id, 'OK', 'connection_failure');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('connection_failure', SQLSTATE, SQLERRM);
    END;
END
$$;
RESET pg_partman.audit_conninfo;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'connection_failure'),
    'Connection failure: error is reported to the caller');
SELECT ok((SELECT s.audit_id = b.audit_id AND s.message IS NOT DISTINCT FROM b.message
        AND s.status IS NOT DISTINCT FROM b.status AND s.step_time = b.step_time
    FROM partman.partman_audit_step s
    JOIN partman_audit_test_before b ON b.step_id = s.step_id AND b.label = 'connection'),
    'Connection failure: no update or transactional fallback occurs');
SELECT ok(coalesce(array_length(dblink.dblink_get_connections(), 1), 0) = 0,
    'Connection failure: no named dblink connections leaked');

-- Coordinator guard: segment execution is rejected before an autonomous update.
SELECT partman.partman_add_audit(:'test_id' || ':segment_parent') AS segment_audit \gset
SELECT partman.partman_add_audit_step(:segment_audit, 'segment_before') AS segment_step \gset
INSERT INTO partman_audit_test_ids VALUES ('segment_parent', :segment_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('segment_step', :segment_audit, :segment_step);
INSERT INTO partman_audit_test_before
SELECT 'segment', s.* FROM partman.partman_audit_step s WHERE s.step_id = :segment_step;
SELECT set_config('partman.audit_test_segment_step', CAST(:segment_step AS text), false);
CREATE FUNCTION pg_temp.partman_audit_update_segment_probe() RETURNS SETOF bigint
    LANGUAGE sql
    EXECUTE ON ALL SEGMENTS
    AS $$ SELECT 1::bigint FROM (SELECT partman.partman_update_audit_step(
        current_setting('partman.audit_test_segment_step')::bigint,
        'OK', 'segment_after')) AS updated $$;
DO $$
BEGIN
    BEGIN
        PERFORM * FROM pg_temp.partman_audit_update_segment_probe();
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('segment_failure', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'segment_failure'),
    'Coordinator guard: segment execution is rejected');
SELECT ok((SELECT s.audit_id = b.audit_id AND s.message = b.message
        AND s.status = b.status AND s.step_time = b.step_time
    FROM partman.partman_audit_step s
    JOIN partman_audit_test_before b ON b.step_id = s.step_id AND b.label = 'segment'),
    'Coordinator guard: segments do not update the audit step');

-- Message handling: all text is quoted as data and verified after every individual update.
-- The exception scenario above covers an actual PostgreSQL SQLERRM value.
SELECT partman.partman_add_audit(:'test_id' || ':message_parent') AS message_audit \gset
SELECT partman.partman_add_audit_step(:message_audit, 'message_before') AS message_step \gset
INSERT INTO partman_audit_test_ids VALUES ('message_parent', :message_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('message_step', :message_audit, :message_step);
CREATE TEMP TABLE partman_audit_test_messages (
    sequence integer
    , expected_message text
    , stored_message text
) DISTRIBUTED BY (sequence);
DO $$
DECLARE
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'message_step');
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
        PERFORM partman.partman_update_audit_step(v_step_id, 'OK', v_message);
        INSERT INTO partman_audit_test_messages
        SELECT i, v_message, message FROM partman.partman_audit_step WHERE step_id = v_step_id;
    END LOOP;
END
$$;
SELECT is((SELECT count(*) FROM partman_audit_test_messages), 6::bigint,
    'Messages: all special-character updates executed');
SELECT ok(NOT EXISTS (SELECT 1 FROM partman_audit_test_messages
    WHERE stored_message IS DISTINCT FROM expected_message),
    'Messages: quotes, backslashes, newlines, Unicode and SQL text preserved');
SELECT ok(to_regclass('partman.partman_audit_step') IS NOT NULL,
    'Messages: SQL-looking input did not affect the audit step table');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE step_id = :message_step),
    1::bigint, 'Messages: every value replaced the same step record');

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
