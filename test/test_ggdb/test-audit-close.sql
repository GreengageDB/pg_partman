-- pg_partman in partman, pgTAP in public; BGW and dblink disabled.
-- Run via pg_prove/psql in autocommit mode. Audit records use caller transactions.
-- Use a fresh test database; the test removes only the audit and step IDs it creates.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT plan(51);

SELECT 'partman_close_audit_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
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
CREATE TEMP TABLE partman_audit_test_before (
    label text
    , audit_id bigint
    , audit_time timestamptz
    , part_table text
    , message text
    , status text
    , end_time timestamptz
) DISTRIBUTED BY (label);
CREATE TEMP TABLE partman_audit_test_steps_before (
    label text
    , step_id bigint
    , audit_id bigint
    , message text
    , status text
    , step_time timestamptz
) DISTRIBUTED BY (label);

SELECT has_function('partman', 'partman_close_audit', ARRAY['bigint'], 'partman_close_audit exists');

-- Basic operation: close one RUNNING audit and preserve every field other than status and end_time.
SELECT partman.partman_add_audit(:'test_id' || ':basic', 'public.basic_table') AS basic_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('basic', :basic_audit, NULL);
INSERT INTO partman_audit_test_before
SELECT 'basic', a.* FROM partman.partman_audit a WHERE a.audit_id = :basic_audit;
SELECT partman.partman_close_audit(:basic_audit);
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :basic_audit),
    'OK', 'Basic: RUNNING status changes to OK');
SELECT ok((SELECT end_time IS NOT NULL FROM partman.partman_audit WHERE audit_id = :basic_audit),
    'Basic: end_time is populated');
SELECT ok((SELECT end_time >= audit_time FROM partman.partman_audit WHERE audit_id = :basic_audit),
    'Basic: end_time is not earlier than audit_time');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :basic_audit),
    1::bigint, 'Basic: audit_id remains unchanged and identifies one record');
SELECT ok((SELECT a.audit_time = b.audit_time FROM partman.partman_audit a
    JOIN partman_audit_test_before b ON b.audit_id = a.audit_id AND b.label = 'basic'
    WHERE a.audit_id = :basic_audit), 'Basic: audit_time remains unchanged');
SELECT is((SELECT part_table FROM partman.partman_audit WHERE audit_id = :basic_audit),
    'public.basic_table', 'Basic: part_table remains unchanged');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :basic_audit),
    :'test_id' || ':basic', 'Basic: message remains unchanged');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE message = :'test_id' || ':basic'),
    1::bigint, 'Basic: closing does not create another audit record');

-- An audit can complete without steps, and closing does not create any.
SELECT partman.partman_add_audit(:'test_id' || ':without_steps') AS without_steps_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('without_steps', :without_steps_audit, NULL);
SELECT partman.partman_close_audit(:without_steps_audit);
SELECT ok((SELECT status = 'OK' AND end_time IS NOT NULL FROM partman.partman_audit
    WHERE audit_id = :without_steps_audit), 'Without steps: audit completes successfully');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :without_steps_audit),
    0::bigint, 'Without steps: no audit steps are created');

-- Closing preserves steps with final and pending statuses, including identifiers and timestamps.
SELECT partman.partman_add_audit(:'test_id' || ':steps_parent') AS steps_audit \gset
SELECT partman.partman_add_audit_step(:steps_audit, :'test_id' || ':steps_ok') AS steps_ok \gset
SELECT partman.partman_add_audit_step(:steps_audit, :'test_id' || ':steps_warning') AS steps_warning \gset
SELECT partman.partman_add_audit_step(:steps_audit, :'test_id' || ':steps_pending') AS steps_pending \gset
INSERT INTO partman_audit_test_ids VALUES ('steps_parent', :steps_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('steps_ok', :steps_audit, :steps_ok);
INSERT INTO partman_audit_test_ids VALUES ('steps_warning', :steps_audit, :steps_warning);
INSERT INTO partman_audit_test_ids VALUES ('steps_pending', :steps_audit, :steps_pending);
SELECT partman.partman_update_audit_step(:steps_ok, 'OK', :'test_id' || ':steps_ok_done');
SELECT partman.partman_update_audit_step(:steps_warning, 'WARNING', :'test_id' || ':steps_warning_done');
INSERT INTO partman_audit_test_steps_before
SELECT 'steps', s.* FROM partman.partman_audit_step s WHERE s.audit_id = :steps_audit;
SELECT partman.partman_close_audit(:steps_audit);
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :steps_audit),
    'OK', 'Steps: parent audit completes independently of step statuses');
SELECT ok((SELECT count(*) = 3 FROM partman.partman_audit_step s
    JOIN partman_audit_test_steps_before b ON b.step_id = s.step_id AND b.label = 'steps'
    WHERE s.audit_id = :steps_audit
        AND s.audit_id = b.audit_id
        AND s.message IS NOT DISTINCT FROM b.message
        AND s.status IS NOT DISTINCT FROM b.status
        AND s.step_time = b.step_time),
    'Steps: identifiers, parents, messages, statuses and timestamps remain unchanged');
SELECT ok((SELECT status = 'PENDING' AND message = :'test_id' || ':steps_pending'
    FROM partman.partman_audit_step WHERE step_id = :steps_pending),
    'Steps: closing does not implicitly complete a pending step');

-- Closing one audit leaves other audits and all of their steps untouched.
SELECT partman.partman_add_audit(:'test_id' || ':isolation_target') AS isolation_target \gset
SELECT partman.partman_add_audit(:'test_id' || ':isolation_a') AS isolation_a \gset
SELECT partman.partman_add_audit(:'test_id' || ':isolation_b') AS isolation_b \gset
SELECT partman.partman_add_audit_step(:isolation_a, :'test_id' || ':isolation_step_a') AS isolation_step_a \gset
SELECT partman.partman_add_audit_step(:isolation_b, :'test_id' || ':isolation_step_b') AS isolation_step_b \gset
INSERT INTO partman_audit_test_ids VALUES ('isolation_target', :isolation_target, NULL);
INSERT INTO partman_audit_test_ids VALUES ('isolation_a', :isolation_a, NULL);
INSERT INTO partman_audit_test_ids VALUES ('isolation_b', :isolation_b, NULL);
INSERT INTO partman_audit_test_ids VALUES ('isolation_step_a', :isolation_a, :isolation_step_a);
INSERT INTO partman_audit_test_ids VALUES ('isolation_step_b', :isolation_b, :isolation_step_b);
INSERT INTO partman_audit_test_before
SELECT 'isolation', a.* FROM partman.partman_audit a WHERE a.audit_id IN (:isolation_a, :isolation_b);
INSERT INTO partman_audit_test_steps_before
SELECT 'isolation', s.* FROM partman.partman_audit_step s
WHERE s.step_id IN (:isolation_step_a, :isolation_step_b);
SELECT partman.partman_close_audit(:isolation_target);
SELECT ok((SELECT status = 'OK' AND end_time IS NOT NULL FROM partman.partman_audit
    WHERE audit_id = :isolation_target), 'Isolation: selected audit is closed');
SELECT ok((SELECT count(*) = 2 FROM partman.partman_audit a
    JOIN partman_audit_test_before b ON b.audit_id = a.audit_id AND b.label = 'isolation'
    WHERE a.audit_time = b.audit_time
        AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message
        AND a.status IS NOT DISTINCT FROM b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time),
    'Isolation: other audits remain completely unchanged');
SELECT ok((SELECT count(*) = 2 FROM partman.partman_audit_step s
    JOIN partman_audit_test_steps_before b ON b.step_id = s.step_id AND b.label = 'isolation'
    WHERE s.audit_id = b.audit_id
        AND s.message IS NOT DISTINCT FROM b.message
        AND s.status IS NOT DISTINCT FROM b.status
        AND s.step_time = b.step_time),
    'Isolation: other audits'' steps remain completely unchanged');

-- The close and ordinary caller work both roll back.
SELECT partman.partman_add_audit(:'test_id' || ':rollback') AS rollback_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('rollback', :rollback_audit, NULL);
BEGIN;
INSERT INTO partman_audit_test_data VALUES (1);
SELECT partman.partman_close_audit(:rollback_audit);
SELECT end_time AS rollback_end_time FROM partman.partman_audit WHERE audit_id = :rollback_audit \gset
ROLLBACK;
SELECT is((SELECT count(*) FROM partman_audit_test_data), 0::bigint,
    'Rollback: ordinary data modification rolls back');
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :rollback_audit),
    'RUNNING', 'Rollback: RUNNING status is restored');
SELECT ok((SELECT end_time IS NULL FROM partman.partman_audit WHERE audit_id = :rollback_audit),
    'Rollback: completion timestamp rolls back');

-- The complete add-step-update-close workflow rolls back with the caller transaction.
BEGIN;
SELECT partman.partman_add_audit(:'test_id' || ':workflow') AS workflow_audit \gset
SELECT partman.partman_add_audit_step(:workflow_audit, :'test_id' || ':workflow_step_1') AS workflow_step_1 \gset
SELECT partman.partman_add_audit_step(:workflow_audit, :'test_id' || ':workflow_step_2') AS workflow_step_2 \gset
SELECT partman.partman_update_audit_step(:workflow_step_1, 'OK', :'test_id' || ':workflow_result_1');
SELECT partman.partman_update_audit_step(:workflow_step_2, 'NOTICE', :'test_id' || ':workflow_result_2');
SELECT partman.partman_close_audit(:workflow_audit);
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES ('workflow', :workflow_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('workflow_step_1', :workflow_audit, :workflow_step_1);
INSERT INTO partman_audit_test_ids VALUES ('workflow_step_2', :workflow_audit, :workflow_step_2);
SELECT ok(NOT EXISTS (SELECT 1 FROM partman.partman_audit WHERE audit_id = :workflow_audit),
    'Workflow: audit rolls back with the caller');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :workflow_audit),
    0::bigint, 'Workflow: all steps roll back');
SELECT ok(NOT EXISTS (SELECT 1 FROM partman.partman_audit_step
    WHERE step_id = :workflow_step_1 AND audit_id = :workflow_audit),
    'Workflow: first step result rolls back');
SELECT ok(NOT EXISTS (SELECT 1 FROM partman.partman_audit_step
    WHERE step_id = :workflow_step_2 AND audit_id = :workflow_audit),
    'Workflow: second step result rolls back');
SELECT is((SELECT count(*) FROM partman.partman_audit_step
    WHERE step_id IN (:workflow_step_1, :workflow_step_2) AND step_time IS NOT NULL),
    0::bigint, 'Workflow: individual step timestamps roll back');

-- A later exception rolls back the close in the PL/pgSQL subtransaction.
SELECT partman.partman_add_audit(:'test_id' || ':subtransaction') AS subtransaction_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('subtransaction', :subtransaction_audit, NULL);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'subtransaction');
BEGIN
    BEGIN
        PERFORM partman.partman_close_audit(v_audit_id);
        RAISE EXCEPTION 'deliberate rollback after close';
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;
END
$$;
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :subtransaction_audit),
    'RUNNING', 'Subtransaction: RUNNING status is restored after caught exception');
SELECT ok((SELECT end_time IS NULL FROM partman.partman_audit WHERE audit_id = :subtransaction_audit),
    'Subtransaction: end_time rolls back after caught exception');

-- The owning transaction sees its close before rollback and the original values afterward.
SELECT partman.partman_add_audit(:'test_id' || ':visibility') AS visibility_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('visibility', :visibility_audit, NULL);
BEGIN;
SELECT partman.partman_close_audit(:visibility_audit);
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :visibility_audit), 'OK',
    'Visibility: owning transaction sees OK before rollback');
SELECT ok((SELECT end_time IS NOT NULL FROM partman.partman_audit WHERE audit_id = :visibility_audit),
    'Visibility: owning transaction sees end_time before rollback');
ROLLBACK;
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :visibility_audit), 'RUNNING',
    'Visibility: RUNNING is restored after caller rollback');
SELECT ok((SELECT end_time IS NULL FROM partman.partman_audit WHERE audit_id = :visibility_audit),
    'Visibility: completion timestamp rolls back');

-- Creation and completion in one transaction use actual times separated by pg_sleep().
CREATE TEMP TABLE partman_audit_test_clock (
    audit_id bigint
    , original_audit_time timestamptz
    , before_close timestamptz
    , after_close timestamptz
) DISTRIBUTED BY (audit_id);
BEGIN;
DO $$
DECLARE
    v_audit_id bigint;
BEGIN
    v_audit_id := partman.partman_add_audit(current_setting('partman.audit_test_id') || ':timestamp');
    INSERT INTO partman_audit_test_clock
    SELECT v_audit_id, audit_time, NULL, NULL FROM partman.partman_audit WHERE audit_id = v_audit_id;
    PERFORM pg_sleep(0.2);
    UPDATE partman_audit_test_clock SET before_close = clock_timestamp() WHERE audit_id = v_audit_id;
    PERFORM partman.partman_close_audit(v_audit_id);
    UPDATE partman_audit_test_clock SET after_close = clock_timestamp() WHERE audit_id = v_audit_id;
END
$$;
COMMIT;
INSERT INTO partman_audit_test_ids
SELECT 'timestamp', audit_id, NULL FROM partman_audit_test_clock;
SELECT ok((SELECT a.audit_time = c.original_audit_time FROM partman.partman_audit a
    JOIN partman_audit_test_clock c ON c.audit_id = a.audit_id),
    'Timestamp: original audit_time is preserved');
SELECT ok((SELECT a.end_time >= c.before_close AND a.end_time <= c.after_close
    FROM partman.partman_audit a JOIN partman_audit_test_clock c ON c.audit_id = a.audit_id),
    'Timestamp: end_time reflects the actual close operation');
SELECT ok((SELECT a.end_time - a.audit_time >= interval '0.18 seconds'
    FROM partman.partman_audit a JOIN partman_audit_test_clock c ON c.audit_id = a.audit_id),
    'Timestamp: elapsed time includes the introduced delay');

-- Repeated completion is supported and records a new actual completion timestamp.
SELECT partman.partman_add_audit(:'test_id' || ':repeated') AS repeated_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('repeated', :repeated_audit, NULL);
SELECT partman.partman_close_audit(:repeated_audit);
SELECT end_time AS repeated_first_end FROM partman.partman_audit WHERE audit_id = :repeated_audit \gset
SELECT pg_sleep(0.05);
SELECT partman.partman_close_audit(:repeated_audit);
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :repeated_audit),
    'OK', 'Repeated: second close succeeds with OK status');
SELECT ok((SELECT end_time > :'repeated_first_end'::timestamptz
    FROM partman.partman_audit WHERE audit_id = :repeated_audit),
    'Repeated: second close refreshes end_time');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :repeated_audit),
    1::bigint, 'Repeated: both calls update the same single audit');

-- The caller decides success, so an audit previously marked FAILED can be closed as OK.
SELECT partman.partman_add_audit(:'test_id' || ':failed') AS failed_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('failed', :failed_audit, NULL);
UPDATE partman.partman_audit SET status = 'FAILED', end_time = clock_timestamp() WHERE audit_id = :failed_audit;
INSERT INTO partman_audit_test_before
SELECT 'failed', a.* FROM partman.partman_audit a WHERE a.audit_id = :failed_audit;
SELECT pg_sleep(0.05);
SELECT partman.partman_close_audit(:failed_audit);
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :failed_audit),
    'OK', 'Failed audit: close sets final status from caller intent');
SELECT ok((SELECT a.end_time > b.end_time FROM partman.partman_audit a
    JOIN partman_audit_test_before b ON b.audit_id = a.audit_id AND b.label = 'failed'),
    'Failed audit: close records a new completion timestamp');
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message
    FROM partman.partman_audit a
    JOIN partman_audit_test_before b ON b.audit_id = a.audit_id AND b.label = 'failed'),
    'Failed audit: descriptive fields remain unchanged');

-- NULL and missing IDs fail without modifying an unrelated audit.
SELECT partman.partman_add_audit(:'test_id' || ':invalid_sentinel') AS invalid_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('invalid_sentinel', :invalid_audit, NULL);
INSERT INTO partman_audit_test_before
SELECT 'invalid', a.* FROM partman.partman_audit a WHERE a.audit_id = :invalid_audit;
DO $$
BEGIN
    BEGIN
        PERFORM partman.partman_close_audit(NULL);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('null_audit_id', SQLSTATE, SQLERRM);
    END;
    BEGIN
        PERFORM partman.partman_close_audit(-1);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('missing_audit_id', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'null_audit_id'),
    'Invalid arguments: NULL audit ID raises an error');
SELECT ok((SELECT error_message LIKE '%non-NULL audit_id%'
    FROM partman_audit_test_errors WHERE label = 'null_audit_id'),
    'Invalid arguments: NULL audit ID reports the validation error');
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'missing_audit_id'),
    'Invalid arguments: nonexistent audit ID raises an error');
SELECT ok((SELECT error_message LIKE '%audit_id -1 does not exist%'
    FROM partman_audit_test_errors WHERE label = 'missing_audit_id'),
    'Invalid arguments: zero affected rows reports a missing audit');
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a
    JOIN partman_audit_test_before b ON b.audit_id = a.audit_id AND b.label = 'invalid'),
    'Invalid arguments: unrelated audit remains completely unchanged');

-- An UPDATE failure is propagated without changing the audit.
SELECT partman.partman_add_audit(:'test_id' || ':update_failure') AS update_failure_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('update_failure', :update_failure_audit, NULL);
INSERT INTO partman_audit_test_before
SELECT 'update_failure', a.* FROM partman.partman_audit a WHERE a.audit_id = :update_failure_audit;
CREATE FUNCTION public.partman_audit_test_block_close() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.audit_id = TG_ARGV[0]::bigint THEN
        RAISE EXCEPTION 'deliberate audit update failure';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER partman_audit_test_block_close
BEFORE UPDATE ON partman.partman_audit
FOR EACH ROW EXECUTE FUNCTION public.partman_audit_test_block_close(:update_failure_audit);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'update_failure');
BEGIN
    BEGIN
        PERFORM partman.partman_close_audit(v_audit_id);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('update_failure', SQLSTATE, SQLERRM);
    END;
END
$$;
DROP TRIGGER partman_audit_test_block_close ON partman.partman_audit;
DROP FUNCTION public.partman_audit_test_block_close();
SELECT ok((SELECT error_message LIKE '%deliberate audit update failure%'
    FROM partman_audit_test_errors WHERE label = 'update_failure'),
    'Update failure: local update error reaches the caller');
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a
    JOIN partman_audit_test_before b ON b.audit_id = a.audit_id AND b.label = 'update_failure'),
    'Update failure: audit remains completely unchanged');
-- Segment execution is rejected before a local update.
SELECT partman.partman_add_audit(:'test_id' || ':segment') AS segment_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('segment', :segment_audit, NULL);
INSERT INTO partman_audit_test_before
SELECT 'segment', a.* FROM partman.partman_audit a WHERE a.audit_id = :segment_audit;
SELECT set_config('partman.audit_test_segment_id', CAST(:segment_audit AS text), false);
CREATE FUNCTION pg_temp.partman_audit_close_segment_probe() RETURNS SETOF bigint
    LANGUAGE sql
    EXECUTE ON ALL SEGMENTS
    AS $$ SELECT 1::bigint FROM (SELECT partman.partman_close_audit(
        current_setting('partman.audit_test_segment_id')::bigint)) AS closed $$;
DO $$
BEGIN
    BEGIN
        PERFORM * FROM pg_temp.partman_audit_close_segment_probe();
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('segment_failure', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'segment_failure'),
    'Coordinator guard: segment execution is rejected');
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a
    JOIN partman_audit_test_before b ON b.audit_id = a.audit_id AND b.label = 'segment'),
    'Coordinator guard: segments do not close the audit');

-- Cleanup: remove test steps before their parents.
DELETE FROM partman.partman_audit_step
WHERE audit_id IN (SELECT audit_id FROM partman_audit_test_ids WHERE audit_id IS NOT NULL);
DELETE FROM partman.partman_audit
WHERE audit_id IN (SELECT audit_id FROM partman_audit_test_ids WHERE audit_id IS NOT NULL);
SELECT is((SELECT count(*) FROM partman.partman_audit_step s
    JOIN partman_audit_test_ids i ON i.audit_id = s.audit_id), 0::bigint,
    'Cleanup: all test-created steps were removed');
SELECT is((SELECT count(*) FROM partman.partman_audit a
    JOIN partman_audit_test_ids i ON i.audit_id = a.audit_id), 0::bigint,
    'Cleanup: all test-created audit IDs were removed');
SELECT * FROM finish();
