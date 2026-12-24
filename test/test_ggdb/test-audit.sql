-- pg_partman in partman, pgTAP in public; BGW and dblink disabled.
-- Run in autocommit mode, preferably in a fresh database.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT no_plan();

SELECT 'partman_audit_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
SELECT set_config('partman.audit_test_id', :'test_id', false);

CREATE TEMP TABLE audit_test_ids (
    label text
    , audit_id bigint
    , step_id bigint
) DISTRIBUTED BY (label);
CREATE TEMP TABLE audit_test_errors (
    label text
    , sqlstate text
    , message text
) DISTRIBUTED BY (label);

SELECT is_empty($$SELECT extname FROM pg_extension WHERE extname = 'dblink'$$,
    'Audit API operates without dblink');

-- Exercise a successful lifecycle and then failure of the same audit. Arbitrary
-- text is checked once here instead of repeated for every API function.
SELECT partman.partman_add_audit(
    :'test_id' || E': quoted \' message\nUnicode Привет 世界; DROP TABLE partman.partman_audit; --',
    'public.audit_test') AS audit_id \gset
INSERT INTO audit_test_ids VALUES ('lifecycle', :audit_id, NULL);
SELECT partman.partman_add_audit_step(:audit_id, :'test_id' || ':step') AS step_id \gset
SELECT partman.partman_add_audit_step(:audit_id, :'test_id' || ':other') AS other_step_id \gset
INSERT INTO audit_test_ids VALUES ('step', :audit_id, :step_id), ('other', :audit_id, :other_step_id);
SELECT step_time AS original_step_time FROM partman.partman_audit_step WHERE step_id = :step_id \gset

SELECT ok(:audit_id > 0 AND :step_id > 0 AND :other_step_id > :step_id,
    'Add functions return distinct positive identifiers');
SELECT ok((SELECT status = 'RUNNING' AND end_time IS NULL AND audit_time IS NOT NULL
        AND part_table = 'public.audit_test'
        AND message = :'test_id' || E': quoted \' message\nUnicode Привет 世界; DROP TABLE partman.partman_audit; --'
    FROM partman.partman_audit WHERE audit_id = :audit_id),
    'New audit preserves its descriptive fields and starts RUNNING');
SELECT ok((SELECT count(*) = 2 AND count(DISTINCT step_id) = 2
        AND bool_and(status = 'PENDING' AND step_time IS NOT NULL)
    FROM partman.partman_audit_step WHERE audit_id = :audit_id),
    'Steps have unique identities, PENDING status, and the correct parent');

SELECT pg_sleep(0.02);
SELECT partman.partman_update_audit_step(:step_id, 'OK', :'test_id' || ':done');
SELECT ok((SELECT status = 'OK' AND message = :'test_id' || ':done'
        AND step_time > :'original_step_time'::timestamptz
    FROM partman.partman_audit_step WHERE step_id = :step_id AND audit_id = :audit_id),
    'Step update changes the selected row and records a later timestamp');
SELECT ok((SELECT status = 'PENDING' AND message = :'test_id' || ':other'
    FROM partman.partman_audit_step WHERE step_id = :other_step_id),
    'Step update leaves the sibling step unchanged');

SELECT partman.partman_close_audit(:audit_id);
SELECT ok((SELECT status = 'OK' AND end_time >= audit_time
        AND part_table = 'public.audit_test'
        AND message = :'test_id' || E': quoted \' message\nUnicode Привет 世界; DROP TABLE partman.partman_audit; --'
    FROM partman.partman_audit WHERE audit_id = :audit_id),
    'Close completes the audit without changing its description');
SELECT ok((SELECT status = 'PENDING' FROM partman.partman_audit_step WHERE step_id = :other_step_id),
    'Close does not invent a result for a pending step');

SELECT partman.partman_fail_audit(:audit_id, :step_id, :'test_id' || ':failure '' diagnostic');
SELECT ok((SELECT status = 'FAILED' AND end_time IS NOT NULL
        AND message = :'test_id' || E': quoted \' message\nUnicode Привет 世界; DROP TABLE partman.partman_audit; --'
    FROM partman.partman_audit WHERE audit_id = :audit_id),
    'Failure marks the parent FAILED and preserves its operation description');
SELECT ok((SELECT status = 'CRITICAL' AND message = :'test_id' || ':failure '' diagnostic'
        AND step_time > :'original_step_time'::timestamptz
    FROM partman.partman_audit_step WHERE step_id = :step_id AND audit_id = :audit_id),
    'Failure records the diagnostic on the selected step');
SELECT partman.partman_fail_audit(:audit_id, :other_step_id);
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :other_step_id),
    :'test_id' || ':other', 'NULL failure diagnostic preserves the existing step message');
SELECT ok(to_regclass('partman.partman_audit') IS NOT NULL,
    'SQL-looking audit text remains data');

-- Parent-only failures append diagnostics and default the table name to NULL.
SELECT partman.partman_add_audit(:'test_id' || ':parent_only') AS parent_only_id \gset
INSERT INTO audit_test_ids VALUES ('parent_only', :parent_only_id, NULL);
SELECT partman.partman_close_audit(:parent_only_id);
SELECT partman.partman_fail_audit(:parent_only_id, p_message => 'initialization failed');
SELECT ok((SELECT status = 'FAILED' AND part_table IS NULL AND end_time IS NOT NULL
        AND message = :'test_id' || E':parent_only\ninitialization failed'
    FROM partman.partman_audit WHERE audit_id = :parent_only_id),
    'Parent-only failure appends its diagnostic and needs no synthetic step');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :parent_only_id),
    0::bigint, 'Parent-only lifecycle creates no steps');

-- A complete lifecycle follows the caller's transaction and subtransaction.
BEGIN;
SELECT partman.partman_add_audit(:'test_id' || ':rollback') AS rollback_id \gset
SELECT partman.partman_add_audit_step(:rollback_id, 'before') AS rollback_step_id \gset
SELECT partman.partman_update_audit_step(:rollback_step_id, 'OK', 'after');
SELECT partman.partman_close_audit(:rollback_id);
SELECT partman.partman_fail_audit(:rollback_id, :rollback_step_id, 'failure');
ROLLBACK;
INSERT INTO audit_test_ids VALUES ('rollback', :rollback_id, :rollback_step_id);
SELECT ok(NOT EXISTS (SELECT 1 FROM partman.partman_audit WHERE audit_id = :rollback_id)
    AND NOT EXISTS (SELECT 1 FROM partman.partman_audit_step WHERE step_id = :rollback_step_id),
    'Transaction rollback removes the complete audit lifecycle');

SELECT partman.partman_add_audit(:'test_id' || ':subtransaction') AS subtransaction_id \gset
SELECT partman.partman_add_audit_step(:subtransaction_id, 'before') AS subtransaction_step_id \gset
INSERT INTO audit_test_ids VALUES ('subtransaction', :subtransaction_id, :subtransaction_step_id);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM audit_test_ids WHERE label = 'subtransaction');
    v_step_id bigint := (SELECT step_id FROM audit_test_ids WHERE label = 'subtransaction');
BEGIN
    BEGIN
        PERFORM partman.partman_update_audit_step(v_step_id, 'OK', 'after');
        PERFORM partman.partman_close_audit(v_audit_id);
        PERFORM partman.partman_fail_audit(v_audit_id, v_step_id, 'failure');
        RAISE EXCEPTION 'deliberate subtransaction rollback';
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;
END
$$;
SELECT ok((SELECT status = 'RUNNING' AND end_time IS NULL
    FROM partman.partman_audit WHERE audit_id = :subtransaction_id)
    AND (SELECT status = 'PENDING' AND message = 'before'
    FROM partman.partman_audit_step WHERE step_id = :subtransaction_step_id),
    'Subtransaction rollback restores the complete prior audit state');

-- Exception mode only warns; ordinary validation errors retain their diagnostics.
SELECT partman.partman_fail_audit(-1, -1, 'exception-only warning', true);
SELECT ok((SELECT status = 'RUNNING' AND end_time IS NULL
    FROM partman.partman_audit WHERE audit_id = :subtransaction_id),
    'Exception mode performs no local audit update');
DO $$
BEGIN
    BEGIN PERFORM partman.partman_add_audit_step(NULL, 'null parent');
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('add_null', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_add_audit_step(-1, 'missing parent');
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('add_missing', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_update_audit_step(NULL, 'OK', 'null step');
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('update_null', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_update_audit_step(-1, 'OK', 'missing step');
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('update_missing', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_close_audit(NULL);
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('close_null', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_close_audit(-1);
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('close_missing', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_fail_audit(NULL, NULL, NULL, NULL);
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('fail_null', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_fail_audit(-1);
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('fail_missing', SQLSTATE, SQLERRM); END;
    BEGIN PERFORM partman.partman_fail_audit(
        (SELECT audit_id FROM audit_test_ids WHERE label = 'subtransaction'),
        (SELECT step_id FROM audit_test_ids WHERE label = 'step'), 'mismatch');
    EXCEPTION WHEN OTHERS THEN INSERT INTO audit_test_errors VALUES ('mismatch', SQLSTATE, SQLERRM); END;
END
$$;
SELECT ok((SELECT count(*) = 9 FROM audit_test_errors)
    AND (SELECT bool_and(message LIKE '%non-NULL%')
        FROM audit_test_errors WHERE label IN ('add_null', 'update_null', 'close_null', 'fail_null'))
    AND (SELECT bool_and(message LIKE '%does not exist%')
        FROM audit_test_errors WHERE label IN ('add_missing', 'update_missing', 'close_missing', 'fail_missing'))
    AND (SELECT message LIKE '%does not belong to audit_id%' FROM audit_test_errors WHERE label = 'mismatch'),
    'Invalid and mismatched identifiers report their specific errors');
SELECT is_empty($$SELECT step_id FROM partman.partman_audit_step
    WHERE message IN ('null parent', 'missing parent', 'mismatch')$$,
    'Rejected calls leave no orphan or mismatched steps');

-- Failure of the second update rolls back the parent update atomically.
CREATE FUNCTION pg_temp.audit_test_block_fail() RETURNS trigger
    LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.step_id = TG_ARGV[0]::bigint THEN
        RAISE EXCEPTION 'deliberate second audit update failure';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER audit_test_block_fail BEFORE UPDATE ON partman.partman_audit_step
FOR EACH ROW EXECUTE FUNCTION pg_temp.audit_test_block_fail(:subtransaction_step_id);
DO $$
BEGIN
    BEGIN
        PERFORM partman.partman_fail_audit(
            (SELECT audit_id FROM audit_test_ids WHERE label = 'subtransaction'),
            (SELECT step_id FROM audit_test_ids WHERE label = 'subtransaction'), 'atomicity');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO audit_test_errors VALUES ('atomicity', SQLSTATE, SQLERRM);
    END;
END
$$;
DROP TRIGGER audit_test_block_fail ON partman.partman_audit_step;
SELECT ok((SELECT message LIKE '%deliberate second audit update failure%'
    FROM audit_test_errors WHERE label = 'atomicity'),
    'Secondary step failure propagates to the caller');
SELECT ok((SELECT status = 'RUNNING' AND end_time IS NULL
    FROM partman.partman_audit WHERE audit_id = :subtransaction_id),
    'Secondary step failure rolls back the parent update');
SELECT ok((SELECT status = 'PENDING' AND message = 'before'
    FROM partman.partman_audit_step WHERE step_id = :subtransaction_step_id),
    'Secondary step failure leaves the original step unchanged');

-- All public wrappers share one concise Greengage coordinator-guard check.
SELECT set_config('partman.audit_test_parent', :subtransaction_id::text, false);
SELECT set_config('partman.audit_test_step', :subtransaction_step_id::text, false);
CREATE FUNCTION pg_temp.audit_segment_probe(p_operation text) RETURNS SETOF bigint
    LANGUAGE plpgsql EXECUTE ON ALL SEGMENTS AS $$
BEGIN
    CASE p_operation
        WHEN 'add' THEN RETURN NEXT partman.partman_add_audit('segment audit');
        WHEN 'add_step' THEN RETURN NEXT partman.partman_add_audit_step(
            current_setting('partman.audit_test_parent')::bigint, 'segment step');
        WHEN 'update' THEN
            PERFORM partman.partman_update_audit_step(current_setting('partman.audit_test_step')::bigint, 'OK', 'segment');
            RETURN NEXT current_setting('partman.audit_test_step')::bigint;
        WHEN 'close' THEN
            PERFORM partman.partman_close_audit(current_setting('partman.audit_test_parent')::bigint);
            RETURN NEXT current_setting('partman.audit_test_parent')::bigint;
        WHEN 'fail' THEN
            PERFORM partman.partman_fail_audit(current_setting('partman.audit_test_parent')::bigint);
            RETURN NEXT current_setting('partman.audit_test_parent')::bigint;
    END CASE;
END
$$;
DO $$
DECLARE
    v_operation text;
BEGIN
    FOREACH v_operation IN ARRAY ARRAY['add', 'add_step', 'update', 'close', 'fail'] LOOP
        BEGIN
            PERFORM * FROM pg_temp.audit_segment_probe(v_operation);
        EXCEPTION WHEN OTHERS THEN
            INSERT INTO audit_test_errors VALUES ('segment_' || v_operation, SQLSTATE, SQLERRM);
        END;
    END LOOP;
END
$$;
SELECT ok((SELECT count(*) = 5 AND bool_and(message LIKE '%Greengage coordinator%')
    FROM audit_test_errors WHERE label LIKE 'segment\_%'),
    'Every audit API rejects segment execution');
SELECT is_empty($$SELECT audit_id FROM partman.partman_audit WHERE message = 'segment audit'$$,
    'Rejected segment calls create no audit records');

DELETE FROM partman.partman_audit_step WHERE audit_id IN (SELECT audit_id FROM audit_test_ids);
DELETE FROM partman.partman_audit WHERE audit_id IN (SELECT audit_id FROM audit_test_ids);
SELECT ok(NOT EXISTS (SELECT 1 FROM partman.partman_audit a
        JOIN audit_test_ids i USING (audit_id))
    AND NOT EXISTS (SELECT 1 FROM partman.partman_audit_step s
        JOIN audit_test_ids i ON i.step_id = s.step_id),
    'Cleanup removes all tracked audit records');
SELECT * FROM finish();
