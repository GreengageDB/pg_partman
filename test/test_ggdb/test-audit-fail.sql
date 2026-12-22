-- pg_partman in partman, dblink in dblink, pgTAP in public; BGW disabled.
-- Run via pg_prove/psql in autocommit mode. Audit records commit independently.
-- Use a fresh test database; the test removes only the audit and step IDs it creates.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT plan(92);

SELECT 'partman_fail_audit_' || pg_backend_pid() || '_' || extract(epoch from clock_timestamp())::bigint AS test_id \gset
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
CREATE TEMP TABLE partman_audit_test_parents_before (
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

SELECT has_function('partman', 'partman_fail_audit', ARRAY['bigint', 'bigint', 'text', 'boolean'],
    'partman_fail_audit exists with the required signature');
SELECT hasnt_function('partman', 'partman_fail_audit', ARRAY['bigint', 'bigint', 'text'],
    'The superseded three-argument function identity is absent');

-- 1. Basic failure without a step preserves the original operation description.
SELECT partman.partman_add_audit(:'test_id' || ':basic', 'public.basic_table') AS basic_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('basic', :basic_audit, NULL);
INSERT INTO partman_audit_test_parents_before
SELECT 'basic', a.* FROM partman.partman_audit a WHERE a.audit_id = :basic_audit;
SELECT partman.partman_fail_audit(:basic_audit);
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :basic_audit),
    'FAILED', 'Basic: audit status changes to FAILED');
SELECT ok((SELECT end_time IS NOT NULL AND end_time >= audit_time
    FROM partman.partman_audit WHERE audit_id = :basic_audit), 'Basic: end_time is populated');
SELECT ok((SELECT a.audit_time = b.audit_time FROM partman.partman_audit a
    JOIN partman_audit_test_parents_before b ON b.audit_id = a.audit_id AND b.label = 'basic'),
    'Basic: audit_time remains unchanged');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :basic_audit),
    :'test_id' || ':basic', 'Basic: original operation message is preserved');
SELECT is((SELECT part_table FROM partman.partman_audit WHERE audit_id = :basic_audit),
    'public.basic_table', 'Basic: part_table remains unchanged');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :basic_audit),
    1::bigint, 'Basic: no additional audit record is created');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :basic_audit),
    0::bigint, 'Basic: no step record is created');

-- 2. Failure with a step updates exactly that step and records the diagnostic.
SELECT partman.partman_add_audit(:'test_id' || ':with_step', 'public.step_table') AS with_step_audit \gset
SELECT partman.partman_add_audit_step(:with_step_audit, :'test_id' || ':step_before') AS with_step_step \gset
INSERT INTO partman_audit_test_ids VALUES ('with_step_parent', :with_step_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('with_step', :with_step_audit, :with_step_step);
INSERT INTO partman_audit_test_steps_before
SELECT 'with_step', s.* FROM partman.partman_audit_step s WHERE s.step_id = :with_step_step;
SELECT pg_sleep(0.05);
SELECT partman.partman_fail_audit(:with_step_audit, :with_step_step, 'Partition creation failed');
SELECT ok((SELECT status = 'FAILED' AND end_time IS NOT NULL
    FROM partman.partman_audit WHERE audit_id = :with_step_audit),
    'With step: parent is FAILED with a completion timestamp');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :with_step_step),
    'CRITICAL', 'With step: specified step is CRITICAL');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :with_step_step),
    'Partition creation failed', 'With step: supplied diagnostic is preserved');
SELECT ok((SELECT s.step_time > b.step_time FROM partman.partman_audit_step s
    JOIN partman_audit_test_steps_before b ON b.step_id = s.step_id AND b.label = 'with_step'),
    'With step: step_time is updated to the actual failure time');
SELECT ok((SELECT step_id = :with_step_step AND audit_id = :with_step_audit
    FROM partman.partman_audit_step WHERE step_id = :with_step_step),
    'With step: original identifiers are preserved');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :with_step_audit),
    :'test_id' || ':with_step', 'With step: parent operation message remains unchanged');

-- Explicit ordinary mode retains autonomous failure logging.
SELECT partman.partman_add_audit(:'test_id' || ':explicit_ordinary') AS explicit_ordinary_audit \gset
SELECT partman.partman_add_audit_step(:explicit_ordinary_audit, 'explicit_ordinary_before') AS explicit_ordinary_step \gset
INSERT INTO partman_audit_test_ids VALUES ('explicit_ordinary_parent', :explicit_ordinary_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('explicit_ordinary_step', :explicit_ordinary_audit, :explicit_ordinary_step);
SELECT partman.partman_fail_audit(:explicit_ordinary_audit, :explicit_ordinary_step,
    'Ordinary failure', p_from_exception => false);
SELECT ok((SELECT status = 'FAILED' AND end_time IS NOT NULL
    FROM partman.partman_audit WHERE audit_id = :explicit_ordinary_audit),
    'Explicit ordinary mode: audit is FAILED with a completion timestamp');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :explicit_ordinary_step),
    'CRITICAL', 'Explicit ordinary mode: specified step is CRITICAL');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :explicit_ordinary_step),
    'Ordinary failure', 'Explicit ordinary mode: supplied diagnostic is preserved');

-- Explicit exception mode only warns and leaves both existing records unchanged.
SELECT partman.partman_add_audit(:'test_id' || ':explicit_exception') AS explicit_exception_audit \gset
SELECT partman.partman_add_audit_step(:explicit_exception_audit, 'explicit_exception_before') AS explicit_exception_step \gset
INSERT INTO partman_audit_test_ids VALUES ('explicit_exception_parent', :explicit_exception_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('explicit_exception_step', :explicit_exception_audit, :explicit_exception_step);
INSERT INTO partman_audit_test_parents_before
SELECT 'explicit_exception', a.* FROM partman.partman_audit a WHERE a.audit_id = :explicit_exception_audit;
INSERT INTO partman_audit_test_steps_before
SELECT 'explicit_exception', s.* FROM partman.partman_audit_step s WHERE s.step_id = :explicit_exception_step;
SELECT partman.partman_fail_audit(:explicit_exception_audit, :explicit_exception_step,
    'Exception failure', p_from_exception => true);
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a JOIN partman_audit_test_parents_before b
        ON b.audit_id = a.audit_id AND b.label = 'explicit_exception'),
    'Explicit exception mode: parent audit remains unchanged');
SELECT ok((SELECT s.audit_id = b.audit_id AND s.message IS NOT DISTINCT FROM b.message
        AND s.status = b.status AND s.step_time = b.step_time
    FROM partman.partman_audit_step s JOIN partman_audit_test_steps_before b
        ON b.step_id = s.step_id AND b.label = 'explicit_exception'),
    'Explicit exception mode: audit step remains unchanged');
SELECT is((SELECT count(*) FROM partman.partman_audit WHERE audit_id = :explicit_exception_audit),
    1::bigint, 'Explicit exception mode: no additional audit record is created');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :explicit_exception_audit),
    1::bigint, 'Explicit exception mode: no additional audit step is created');

-- 3. A NULL diagnostic marks the step critical without erasing its existing message.
SELECT partman.partman_add_audit(:'test_id' || ':null_message') AS null_message_audit \gset
SELECT partman.partman_add_audit_step(:null_message_audit, :'test_id' || ':existing_step_message') AS null_message_step \gset
INSERT INTO partman_audit_test_ids VALUES ('null_message_parent', :null_message_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('null_message_step', :null_message_audit, :null_message_step);
SELECT partman.partman_fail_audit(:null_message_audit, :null_message_step);
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :null_message_step),
    'CRITICAL', 'NULL diagnostic: step becomes CRITICAL');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :null_message_step),
    :'test_id' || ':existing_step_message', 'NULL diagnostic: existing step message is preserved');

-- 4. A failure before step initialization appends the diagnostic to the parent description.
SELECT partman.partman_add_audit(:'test_id' || ':before_first_step') AS before_first_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('before_first_step', :before_first_audit, NULL);
SELECT partman.partman_fail_audit(:before_first_audit, p_message => 'Initialization failed');
SELECT ok((SELECT status = 'FAILED' AND end_time IS NOT NULL
    FROM partman.partman_audit WHERE audit_id = :before_first_audit),
    'Before first step: parent failure is persisted');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :before_first_audit),
    :'test_id' || ':before_first_step' || E'\nInitialization failed',
    'Before first step: operation description and diagnostic remain available');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :before_first_audit),
    0::bigint, 'Before first step: no synthetic step is created');

-- 5. Ordinary failure logging returns normally and subsequent caller work commits.
BEGIN;
SELECT partman.partman_add_audit(:'test_id' || ':ordinary') AS ordinary_audit \gset
SELECT partman.partman_add_audit_step(:ordinary_audit, 'ordinary_before') AS ordinary_step \gset
SELECT partman.partman_fail_audit(:ordinary_audit, :ordinary_step, 'ordinary failure');
INSERT INTO partman_audit_test_data VALUES (1);
COMMIT;
INSERT INTO partman_audit_test_ids VALUES ('ordinary_parent', :ordinary_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('ordinary_step', :ordinary_audit, :ordinary_step);
SELECT is((SELECT count(*) FROM partman_audit_test_data WHERE id = 1), 1::bigint,
    'Ordinary failure: subsequent caller modification commits');
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :ordinary_audit),
    'FAILED', 'Ordinary failure: audit is FAILED without an exception');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :ordinary_step),
    'CRITICAL', 'Ordinary failure: specified step is CRITICAL');

-- 6. The complete history and failure diagnostic survive explicit caller rollback.
BEGIN;
SELECT partman.partman_add_audit(:'test_id' || ':rollback') AS rollback_audit \gset
SELECT partman.partman_add_audit_step(:rollback_audit, 'rollback_1_before') AS rollback_step_1 \gset
SELECT partman.partman_add_audit_step(:rollback_audit, 'rollback_2_before') AS rollback_step_2 \gset
SELECT partman.partman_add_audit_step(:rollback_audit, 'rollback_3_before') AS rollback_step_3 \gset
SELECT partman.partman_update_audit_step(:rollback_step_1, 'OK', 'rollback_1_done');
SELECT partman.partman_fail_audit(:rollback_audit, :rollback_step_2, 'rollback diagnostic');
INSERT INTO partman_audit_test_data VALUES (2);
ROLLBACK;
INSERT INTO partman_audit_test_ids VALUES ('rollback_parent', :rollback_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('rollback_1', :rollback_audit, :rollback_step_1);
INSERT INTO partman_audit_test_ids VALUES ('rollback_2', :rollback_audit, :rollback_step_2);
INSERT INTO partman_audit_test_ids VALUES ('rollback_3', :rollback_audit, :rollback_step_3);
SELECT is((SELECT count(*) FROM partman_audit_test_data WHERE id = 2), 0::bigint,
    'Rollback: ordinary caller modification rolls back');
SELECT ok((SELECT status = 'FAILED' AND end_time IS NOT NULL
    FROM partman.partman_audit WHERE audit_id = :rollback_audit),
    'Rollback: failure status and end_time survive');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :rollback_audit),
    3::bigint, 'Rollback: complete step history survives');
SELECT ok((SELECT status = 'OK' AND message = 'rollback_1_done'
    FROM partman.partman_audit_step WHERE step_id = :rollback_step_1),
    'Rollback: earlier completed step survives unchanged');
SELECT ok((SELECT status = 'CRITICAL' AND message = 'rollback diagnostic'
    FROM partman.partman_audit_step WHERE step_id = :rollback_step_2),
    'Rollback: failure diagnostic survives');
SELECT ok((SELECT status = 'PENDING' AND message = 'rollback_3_before'
    FROM partman.partman_audit_step WHERE step_id = :rollback_step_3),
    'Rollback: unrelated pending step remains pending');

-- 7. Exception-mode logging warns without audit updates; bare RAISE preserves the original error.
SELECT partman.partman_add_audit(:'test_id' || ':exception') AS exception_audit \gset
SELECT partman.partman_add_audit_step(:exception_audit, 'exception_before') AS exception_step \gset
INSERT INTO partman_audit_test_ids VALUES ('exception_parent', :exception_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('exception_step', :exception_audit, :exception_step);
INSERT INTO partman_audit_test_parents_before
SELECT 'exception', a.* FROM partman.partman_audit a WHERE a.audit_id = :exception_audit;
INSERT INTO partman_audit_test_steps_before
SELECT 'exception', s.* FROM partman.partman_audit_step s WHERE s.step_id = :exception_step;
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'exception_parent');
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'exception_step');
    v_state text;
    v_message text;
BEGIN
    BEGIN
        BEGIN
            PERFORM 1 / 0;
        EXCEPTION WHEN OTHERS THEN
            PERFORM partman.partman_fail_audit(v_audit_id, v_step_id,
                p_message => 'ERROR: ' || SQLERRM, p_from_exception => true);
            RAISE;
        END;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors VALUES ('original_exception', v_state, v_message);
    END;
END
$$;
SELECT is((SELECT sqlstate FROM partman_audit_test_errors WHERE label = 'original_exception'),
    '22012', 'Exception: original SQLSTATE reaches the caller');
SELECT is((SELECT error_message FROM partman_audit_test_errors WHERE label = 'original_exception'),
    'division by zero', 'Exception: original message reaches the caller');
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a JOIN partman_audit_test_parents_before b
        ON b.audit_id = a.audit_id AND b.label = 'exception'),
    'Exception: parent audit remains unchanged after original exception propagation');
SELECT ok((SELECT s.audit_id = b.audit_id AND s.message IS NOT DISTINCT FROM b.message
        AND s.status = b.status AND s.step_time = b.step_time
    FROM partman.partman_audit_step s JOIN partman_audit_test_steps_before b
        ON b.step_id = s.step_id AND b.label = 'exception'),
    'Exception: audit step remains unchanged after original exception propagation');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :exception_audit),
    1::bigint, 'Exception: no additional audit step is created');

-- 8. An exception before the first step warns without parent-only diagnostic logging.
SELECT partman.partman_add_audit(:'test_id' || ':exception_no_step') AS exception_no_step_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('exception_no_step', :exception_no_step_audit, NULL);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'exception_no_step');
    v_state text;
    v_message text;
BEGIN
    BEGIN
        BEGIN
            PERFORM 1 / 0;
        EXCEPTION WHEN OTHERS THEN
            PERFORM partman.partman_fail_audit(v_audit_id, p_step_id => NULL,
                p_message => 'ERROR: ' || SQLERRM, p_from_exception => true);
            RAISE;
        END;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors VALUES ('exception_no_step', v_state, v_message);
    END;
END
$$;
SELECT is((SELECT sqlstate FROM partman_audit_test_errors WHERE label = 'exception_no_step'),
    '22012', 'Exception before step: original SQLSTATE is preserved');
SELECT ok((SELECT status = 'RUNNING' AND end_time IS NULL
    FROM partman.partman_audit WHERE audit_id = :exception_no_step_audit),
    'Exception before step: parent audit remains unchanged');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :exception_no_step_audit),
    :'test_id' || ':exception_no_step',
    'Exception before step: original operation description is preserved');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id = :exception_no_step_audit),
    0::bigint, 'Exception before step: no step is invented');

-- 9. Invalid identifiers in exception mode cannot replace the original exception.
SELECT partman.partman_add_audit(:'test_id' || ':secondary_true') AS secondary_true_audit \gset
SELECT partman.partman_add_audit_step(:secondary_true_audit, 'secondary_true_before') AS secondary_true_step \gset
INSERT INTO partman_audit_test_ids VALUES ('secondary_true_parent', :secondary_true_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('secondary_true_step', :secondary_true_audit, :secondary_true_step);
INSERT INTO partman_audit_test_parents_before
SELECT 'secondary_true', a.* FROM partman.partman_audit a WHERE a.audit_id = :secondary_true_audit;
INSERT INTO partman_audit_test_steps_before
SELECT 'secondary_true', s.* FROM partman.partman_audit_step s WHERE s.step_id = :secondary_true_step;
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'secondary_true_parent');
    v_state text;
    v_message text;
BEGIN
    BEGIN
        BEGIN
            PERFORM 1 / 0;
        EXCEPTION WHEN OTHERS THEN
            PERFORM partman.partman_fail_audit(v_audit_id, -1, 'secondary logging failure', true);
            RAISE;
        END;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors VALUES ('secondary_true', v_state, v_message);
    END;
END
$$;
SELECT is((SELECT sqlstate FROM partman_audit_test_errors WHERE label = 'secondary_true'),
    '22012', 'Secondary failure (exception mode): original SQLSTATE is preserved');
SELECT is((SELECT error_message FROM partman_audit_test_errors WHERE label = 'secondary_true'),
    'division by zero', 'Secondary failure (exception mode): original message is preserved');
SELECT ok((SELECT a.status = b.status AND a.end_time IS NOT DISTINCT FROM b.end_time
        AND a.message IS NOT DISTINCT FROM b.message AND a.audit_time = b.audit_time
    FROM partman.partman_audit a JOIN partman_audit_test_parents_before b
        ON b.audit_id = a.audit_id AND b.label = 'secondary_true'),
    'Secondary failure (exception mode): no partial parent update commits');
SELECT ok((SELECT s.status = b.status AND s.message IS NOT DISTINCT FROM b.message AND s.step_time = b.step_time
    FROM partman.partman_audit_step s JOIN partman_audit_test_steps_before b
        ON b.step_id = s.step_id AND b.label = 'secondary_true'),
    'Secondary failure (exception mode): existing step remains unchanged');

SELECT partman.partman_add_audit(:'test_id' || ':secondary_false') AS secondary_false_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('secondary_false', :secondary_false_audit, NULL);
INSERT INTO partman_audit_test_parents_before
SELECT 'secondary_false', a.* FROM partman.partman_audit a WHERE a.audit_id = :secondary_false_audit;
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'secondary_false');
    v_message text;
BEGIN
    BEGIN
        BEGIN
            PERFORM 1 / 0;
        EXCEPTION WHEN OTHERS THEN
            PERFORM partman.partman_fail_audit(v_audit_id, -1, 'secondary logging failure', false);
            RAISE;
        END;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
        INSERT INTO partman_audit_test_errors VALUES ('secondary_false', SQLSTATE, v_message);
    END;
END
$$;
SELECT ok((SELECT error_message LIKE '%step_id -1 does not exist%'
    FROM partman_audit_test_errors WHERE label = 'secondary_false'),
    'Secondary failure (ordinary mode): logging error is reported normally');
SELECT ok((SELECT a.status = b.status AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a JOIN partman_audit_test_parents_before b
        ON b.audit_id = a.audit_id AND b.label = 'secondary_false'),
    'Secondary failure (ordinary mode): parent update rolls back');

-- 10. A trigger failure during the second UPDATE rolls back the first UPDATE.
SELECT partman.partman_add_audit(:'test_id' || ':atomicity') AS atomicity_audit \gset
SELECT partman.partman_add_audit_step(:atomicity_audit, 'atomicity_before') AS atomicity_step \gset
INSERT INTO partman_audit_test_ids VALUES ('atomicity_parent', :atomicity_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('atomicity_step', :atomicity_audit, :atomicity_step);
INSERT INTO partman_audit_test_parents_before
SELECT 'atomicity', a.* FROM partman.partman_audit a WHERE a.audit_id = :atomicity_audit;
INSERT INTO partman_audit_test_steps_before
SELECT 'atomicity', s.* FROM partman.partman_audit_step s WHERE s.step_id = :atomicity_step;
CREATE FUNCTION public.partman_audit_test_block_fail_step() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.step_id = TG_ARGV[0]::bigint THEN
        RAISE EXCEPTION 'deliberate failure during second audit modification';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER partman_audit_test_block_fail_step
BEFORE UPDATE ON partman.partman_audit_step
FOR EACH ROW EXECUTE FUNCTION public.partman_audit_test_block_fail_step(:atomicity_step);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'atomicity_parent');
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'atomicity_step');
BEGIN
    BEGIN
        PERFORM partman.partman_fail_audit(v_audit_id, v_step_id, 'atomicity diagnostic');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('atomicity', SQLSTATE, SQLERRM);
    END;
END
$$;
DROP TRIGGER partman_audit_test_block_fail_step ON partman.partman_audit_step;
DROP FUNCTION public.partman_audit_test_block_fail_step();
SELECT ok((SELECT error_message LIKE '%deliberate failure during second audit modification%'
    FROM partman_audit_test_errors WHERE label = 'atomicity'),
    'Atomicity: second-modification failure reaches the caller');
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a JOIN partman_audit_test_parents_before b
        ON b.audit_id = a.audit_id AND b.label = 'atomicity'),
    'Atomicity: first parent modification rolls back completely');
SELECT ok((SELECT s.audit_id = b.audit_id AND s.message IS NOT DISTINCT FROM b.message
        AND s.status = b.status AND s.step_time = b.step_time
    FROM partman.partman_audit_step s JOIN partman_audit_test_steps_before b
        ON b.step_id = s.step_id AND b.label = 'atomicity'),
    'Atomicity: failed step retains every original value');

-- 11. A step belonging to another audit is rejected without modifying either audit.
SELECT partman.partman_add_audit(:'test_id' || ':mismatch_a') AS mismatch_audit_a \gset
SELECT partman.partman_add_audit(:'test_id' || ':mismatch_b') AS mismatch_audit_b \gset
SELECT partman.partman_add_audit_step(:mismatch_audit_a, 'mismatch_a_before') AS mismatch_step_a \gset
SELECT partman.partman_add_audit_step(:mismatch_audit_b, 'mismatch_b_before') AS mismatch_step_b \gset
INSERT INTO partman_audit_test_ids VALUES ('mismatch_parent_a', :mismatch_audit_a, NULL);
INSERT INTO partman_audit_test_ids VALUES ('mismatch_parent_b', :mismatch_audit_b, NULL);
INSERT INTO partman_audit_test_ids VALUES ('mismatch_step_a', :mismatch_audit_a, :mismatch_step_a);
INSERT INTO partman_audit_test_ids VALUES ('mismatch_step_b', :mismatch_audit_b, :mismatch_step_b);
INSERT INTO partman_audit_test_parents_before
SELECT 'mismatch', a.* FROM partman.partman_audit a WHERE a.audit_id IN (:mismatch_audit_a, :mismatch_audit_b);
INSERT INTO partman_audit_test_steps_before
SELECT 'mismatch', s.* FROM partman.partman_audit_step s WHERE s.step_id IN (:mismatch_step_a, :mismatch_step_b);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'mismatch_parent_a');
    v_step_id bigint := (SELECT step_id FROM partman_audit_test_ids WHERE label = 'mismatch_step_b');
BEGIN
    BEGIN
        PERFORM partman.partman_fail_audit(v_audit_id, v_step_id, 'must not be recorded');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('mismatch', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok((SELECT error_message LIKE '%does not belong to audit_id%'
    FROM partman_audit_test_errors WHERE label = 'mismatch'),
    'Mismatched identifiers: ownership error is reported');
SELECT ok((SELECT count(*) = 2 FROM partman.partman_audit a
    JOIN partman_audit_test_parents_before b ON b.audit_id = a.audit_id AND b.label = 'mismatch'
    WHERE a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time),
    'Mismatched identifiers: neither audit is modified');
SELECT ok((SELECT count(*) = 2 FROM partman.partman_audit_step s
    JOIN partman_audit_test_steps_before b ON b.step_id = s.step_id AND b.label = 'mismatch'
    WHERE s.audit_id = b.audit_id AND s.message IS NOT DISTINCT FROM b.message
        AND s.status = b.status AND s.step_time = b.step_time),
    'Mismatched identifiers: neither step is modified');

-- 12. Completed, pending and otherwise unrelated steps retain their original values.
SELECT partman.partman_add_audit(:'test_id' || ':unrelated') AS unrelated_audit \gset
SELECT partman.partman_add_audit_step(:unrelated_audit, 'unrelated_ok') AS unrelated_step_ok \gset
SELECT partman.partman_add_audit_step(:unrelated_audit, 'unrelated_failed') AS unrelated_step_failed \gset
SELECT partman.partman_add_audit_step(:unrelated_audit, 'unrelated_pending') AS unrelated_step_pending \gset
INSERT INTO partman_audit_test_ids VALUES ('unrelated_parent', :unrelated_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('unrelated_ok', :unrelated_audit, :unrelated_step_ok);
INSERT INTO partman_audit_test_ids VALUES ('unrelated_failed', :unrelated_audit, :unrelated_step_failed);
INSERT INTO partman_audit_test_ids VALUES ('unrelated_pending', :unrelated_audit, :unrelated_step_pending);
SELECT partman.partman_update_audit_step(:unrelated_step_ok, 'OK', 'unrelated_ok_done');
SELECT partman.partman_update_audit_step(:unrelated_step_pending, 'WARNING', 'unrelated_pending_warning');
INSERT INTO partman_audit_test_steps_before
SELECT 'unrelated', s.* FROM partman.partman_audit_step s
WHERE s.step_id IN (:unrelated_step_ok, :unrelated_step_pending);
SELECT partman.partman_fail_audit(:unrelated_audit, :unrelated_step_failed, 'selected failure');
SELECT is((SELECT status FROM partman.partman_audit_step WHERE step_id = :unrelated_step_failed),
    'CRITICAL', 'Unrelated steps: selected step fails');
SELECT ok((SELECT count(*) = 2 FROM partman.partman_audit_step s
    JOIN partman_audit_test_steps_before b ON b.step_id = s.step_id AND b.label = 'unrelated'
    WHERE s.audit_id = b.audit_id AND s.message IS NOT DISTINCT FROM b.message
        AND s.status = b.status AND s.step_time = b.step_time),
    'Unrelated steps: statuses, messages, timestamps and parents are unchanged');

-- 13. A second session sees both updates before and after caller rollback.
SELECT partman.partman_add_audit(:'test_id' || ':visibility') AS visibility_audit \gset
SELECT partman.partman_add_audit_step(:visibility_audit, 'visibility_before') AS visibility_step \gset
INSERT INTO partman_audit_test_ids VALUES ('visibility_parent', :visibility_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('visibility_step', :visibility_audit, :visibility_step);
BEGIN;
SELECT partman.partman_fail_audit(:visibility_audit, :visibility_step, 'visibility diagnostic');
SELECT audit_status AS visible_audit_before, step_status AS visible_step_before,
    step_message AS visible_message_before
FROM dblink.dblink(
    partman._partman_audit_conninfo(),
    format('SELECT a.status, s.status, s.message FROM partman.partman_audit a
        JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id
        WHERE a.audit_id = %s AND s.step_id = %s', :visibility_audit, :visibility_step),
    true
) AS t (audit_status text, step_status text, step_message text) \gset
SELECT is(CAST(:'visible_audit_before' AS text), 'FAILED',
    'Visibility: second session sees FAILED audit before caller rollback');
SELECT is(CAST(:'visible_step_before' AS text), 'CRITICAL',
    'Visibility: second session sees CRITICAL step before caller rollback');
ROLLBACK;
SELECT audit_status AS visible_audit_after, step_status AS visible_step_after,
    step_message AS visible_message_after
FROM dblink.dblink(
    partman._partman_audit_conninfo(),
    format('SELECT a.status, s.status, s.message FROM partman.partman_audit a
        JOIN partman.partman_audit_step s ON s.audit_id = a.audit_id
        WHERE a.audit_id = %s AND s.step_id = %s', :visibility_audit, :visibility_step),
    true
) AS t (audit_status text, step_status text, step_message text) \gset
SELECT is(CAST(:'visible_audit_after' AS text), 'FAILED',
    'Visibility: FAILED audit remains visible after caller rollback');
SELECT is(CAST(:'visible_step_after' AS text), 'CRITICAL',
    'Visibility: CRITICAL step remains visible after caller rollback');
SELECT is(CAST(:'visible_message_after' AS text), CAST(:'visible_message_before' AS text),
    'Visibility: committed diagnostic remains unchanged after rollback');

-- 14. Both timestamps use actual failure time within one PL/pgSQL invocation.
CREATE TEMP TABLE partman_audit_test_clock (
    audit_id bigint
    , step_id bigint
    , original_audit_time timestamptz
    , before_fail timestamptz
    , after_fail timestamptz
) DISTRIBUTED BY (audit_id);
BEGIN;
DO $$
DECLARE
    v_audit_id bigint;
    v_step_id bigint;
BEGIN
    v_audit_id := partman.partman_add_audit(current_setting('partman.audit_test_id') || ':timestamp');
    v_step_id := partman.partman_add_audit_step(v_audit_id, 'timestamp_before');
    INSERT INTO partman_audit_test_clock
    SELECT v_audit_id, v_step_id, audit_time, NULL, NULL
    FROM partman.partman_audit WHERE audit_id = v_audit_id;
    PERFORM pg_sleep(0.2);
    UPDATE partman_audit_test_clock SET before_fail = clock_timestamp() WHERE audit_id = v_audit_id;
    PERFORM partman.partman_fail_audit(v_audit_id, v_step_id, 'timestamp diagnostic');
    UPDATE partman_audit_test_clock SET after_fail = clock_timestamp() WHERE audit_id = v_audit_id;
END
$$;
COMMIT;
INSERT INTO partman_audit_test_ids
SELECT 'timestamp_parent', audit_id, NULL FROM partman_audit_test_clock;
INSERT INTO partman_audit_test_ids
SELECT 'timestamp_step', audit_id, step_id FROM partman_audit_test_clock;
SELECT ok((SELECT a.audit_time = c.original_audit_time FROM partman.partman_audit a
    JOIN partman_audit_test_clock c ON c.audit_id = a.audit_id),
    'Timestamp: original audit_time remains unchanged');
SELECT ok((SELECT a.end_time >= c.before_fail AND a.end_time <= c.after_fail
    FROM partman.partman_audit a JOIN partman_audit_test_clock c ON c.audit_id = a.audit_id),
    'Timestamp: audit end_time reflects actual failure time');
SELECT ok((SELECT s.step_time >= c.before_fail AND s.step_time <= c.after_fail
    FROM partman.partman_audit_step s JOIN partman_audit_test_clock c ON c.step_id = s.step_id),
    'Timestamp: step_time reflects actual failure time');
SELECT ok((SELECT a.end_time - a.audit_time >= interval '0.18 seconds'
    FROM partman.partman_audit a JOIN partman_audit_test_clock c ON c.audit_id = a.audit_id),
    'Timestamp: end_time includes the introduced delay');

-- 15. Repeated failure refreshes both timestamps and replaces a step diagnostic.
SELECT partman.partman_add_audit(:'test_id' || ':repeated') AS repeated_audit \gset
SELECT partman.partman_add_audit_step(:repeated_audit, 'repeated_before') AS repeated_step \gset
INSERT INTO partman_audit_test_ids VALUES ('repeated_parent', :repeated_audit, NULL);
INSERT INTO partman_audit_test_ids VALUES ('repeated_step', :repeated_audit, :repeated_step);
SELECT partman.partman_fail_audit(:repeated_audit, :repeated_step, 'first failure');
SELECT end_time AS repeated_first_end FROM partman.partman_audit WHERE audit_id = :repeated_audit \gset
SELECT step_time AS repeated_first_step_time FROM partman.partman_audit_step WHERE step_id = :repeated_step \gset
SELECT pg_sleep(0.05);
SELECT partman.partman_fail_audit(:repeated_audit, :repeated_step, 'second failure');
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :repeated_audit),
    'FAILED', 'Repeated: second failure succeeds and retains FAILED');
SELECT ok((SELECT end_time > :'repeated_first_end'::timestamptz
    FROM partman.partman_audit WHERE audit_id = :repeated_audit),
    'Repeated: second failure refreshes end_time');
SELECT ok((SELECT step_time > :'repeated_first_step_time'::timestamptz
    FROM partman.partman_audit_step WHERE step_id = :repeated_step),
    'Repeated: second failure refreshes step_time');
SELECT is((SELECT message FROM partman.partman_audit_step WHERE step_id = :repeated_step),
    'second failure', 'Repeated: latest step diagnostic replaces the previous diagnostic');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :repeated_audit),
    :'test_id' || ':repeated', 'Repeated: step failures do not alter the parent description');
SELECT partman.partman_close_audit(:repeated_audit);
SELECT partman.partman_fail_audit(:repeated_audit);
SELECT is((SELECT status FROM partman.partman_audit WHERE audit_id = :repeated_audit),
    'FAILED', 'Previously OK audit: failure changes status to FAILED');

-- Required and optional argument behavior, including NULL p_from_exception (ordinary mode).
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'basic');
BEGIN
    BEGIN
        PERFORM partman.partman_fail_audit(NULL);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('null_audit', SQLSTATE, SQLERRM);
    END;
    BEGIN
        PERFORM partman.partman_fail_audit(NULL, NULL, NULL, NULL);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('null_from_exception', SQLSTATE, SQLERRM);
    END;
    BEGIN
        PERFORM partman.partman_fail_audit(-1);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('missing_audit', SQLSTATE, SQLERRM);
    END;
    PERFORM partman.partman_fail_audit(NULL, p_from_exception => true);
    PERFORM partman.partman_fail_audit(-1, p_from_exception => true);
    INSERT INTO partman_audit_test_errors VALUES ('exception_validation_returned', NULL, NULL);
END
$$;
SELECT ok((SELECT error_message LIKE '%non-NULL audit_id%'
    FROM partman_audit_test_errors WHERE label = 'null_audit'),
    'Invalid arguments: NULL audit ID raises a validation error');
SELECT ok((SELECT error_message LIKE '%non-NULL audit_id%'
    FROM partman_audit_test_errors WHERE label = 'null_from_exception'),
    'Invalid arguments: NULL p_from_exception uses ordinary error handling');
SELECT ok((SELECT error_message LIKE '%audit_id -1 does not exist%'
    FROM partman_audit_test_errors WHERE label = 'missing_audit'),
    'Invalid arguments: nonexistent audit reports zero affected rows');
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'exception_validation_returned'),
    'Invalid arguments: exception mode warns and returns for invalid audit IDs');

-- Connection failures follow the selected error policy and never fall back to caller logging.
SELECT partman.partman_add_audit(:'test_id' || ':connection') AS connection_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('connection', :connection_audit, NULL);
INSERT INTO partman_audit_test_parents_before
SELECT 'connection', a.* FROM partman.partman_audit a WHERE a.audit_id = :connection_audit;
SELECT set_config('pg_partman.audit_conninfo', 'host=/tmp port=1 connect_timeout=1', false);
DO $$
DECLARE
    v_audit_id bigint := (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'connection');
BEGIN
    BEGIN
        PERFORM partman.partman_fail_audit(v_audit_id);
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('connection_false', SQLSTATE, SQLERRM);
    END;
    PERFORM partman.partman_fail_audit(v_audit_id, p_from_exception => true);
    INSERT INTO partman_audit_test_errors VALUES ('connection_true_returned', NULL, NULL);
END
$$;
RESET pg_partman.audit_conninfo;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'connection_false'),
    'Connection failure: ordinary mode reports the connection error');
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'connection_true_returned'),
    'Connection failure: exception mode warns and returns');
SELECT ok((SELECT a.audit_time = b.audit_time AND a.part_table IS NOT DISTINCT FROM b.part_table
        AND a.message IS NOT DISTINCT FROM b.message AND a.status = b.status
        AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a JOIN partman_audit_test_parents_before b
        ON b.audit_id = a.audit_id AND b.label = 'connection'),
    'Connection failure: no transactional logging fallback occurs');
SELECT ok(coalesce(array_length(dblink.dblink_get_connections(), 1), 0) = 0,
    'Connection failure: no named dblink connections leak');

-- Segment execution is rejected before any autonomous update.
SELECT partman.partman_add_audit(:'test_id' || ':segment') AS segment_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('segment', :segment_audit, NULL);
INSERT INTO partman_audit_test_parents_before
SELECT 'segment', a.* FROM partman.partman_audit a WHERE a.audit_id = :segment_audit;
SELECT set_config('partman.audit_test_segment_id', CAST(:segment_audit AS text), false);
CREATE FUNCTION pg_temp.partman_audit_fail_segment_probe() RETURNS SETOF bigint
    LANGUAGE sql
    EXECUTE ON ALL SEGMENTS
    AS $$ SELECT 1::bigint FROM (SELECT partman.partman_fail_audit(
        current_setting('partman.audit_test_segment_id')::bigint)) AS failed $$;
DO $$
BEGIN
    BEGIN
        PERFORM * FROM pg_temp.partman_audit_fail_segment_probe();
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO partman_audit_test_errors VALUES ('segment_failure', SQLSTATE, SQLERRM);
    END;
END
$$;
SELECT ok(EXISTS (SELECT 1 FROM partman_audit_test_errors WHERE label = 'segment_failure'),
    'Coordinator guard: segment execution is rejected');
SELECT ok((SELECT a.status = b.status AND a.end_time IS NOT DISTINCT FROM b.end_time
    FROM partman.partman_audit a JOIN partman_audit_test_parents_before b
        ON b.audit_id = a.audit_id AND b.label = 'segment'),
    'Coordinator guard: segments do not fail the audit');

-- 17. Arbitrary diagnostic text remains data through remote quoting and storage.
CREATE TEMP TABLE partman_audit_test_messages (
    sequence integer
    , expected_message text
    , stored_message text
) DISTRIBUTED BY (sequence);
DO $$
DECLARE
    v_audit_id bigint;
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
    v_audit_id := partman.partman_add_audit(current_setting('partman.audit_test_id') || ':messages');
    v_step_id := partman.partman_add_audit_step(v_audit_id, 'message_before');
    INSERT INTO partman_audit_test_ids VALUES ('messages_parent', v_audit_id, NULL);
    INSERT INTO partman_audit_test_ids VALUES ('messages_step', v_audit_id, v_step_id);
    FOR i IN 1..array_length(v_messages, 1) LOOP
        v_message := current_setting('partman.audit_test_id') || ':message_' || i || ':' || v_messages[i];
        PERFORM partman.partman_fail_audit(v_audit_id, v_step_id, v_message);
        INSERT INTO partman_audit_test_messages
        SELECT i, v_message, message FROM partman.partman_audit_step WHERE step_id = v_step_id;
    END LOOP;
END
$$;
SELECT is((SELECT count(*) FROM partman_audit_test_messages), 6::bigint,
    'Messages: all special-character diagnostics were recorded');
SELECT ok(NOT EXISTS (SELECT 1 FROM partman_audit_test_messages
    WHERE stored_message IS DISTINCT FROM expected_message),
    'Messages: quotes, backslashes, newlines, Unicode and SQL text are preserved');
SELECT ok(to_regclass('partman.partman_audit_step') IS NOT NULL,
    'Messages: SQL-looking diagnostic did not alter the audit step table');
SELECT is((SELECT count(*) FROM partman.partman_audit_step WHERE audit_id =
    (SELECT audit_id FROM partman_audit_test_ids WHERE label = 'messages_parent')),
    1::bigint, 'Messages: repeated diagnostics update the same single step');

SELECT partman.partman_add_audit(NULL) AS null_parent_message_audit \gset
INSERT INTO partman_audit_test_ids VALUES ('null_parent_message', :null_parent_message_audit, NULL);
SELECT partman.partman_fail_audit(:null_parent_message_audit,
    p_message => 'parent '' diagnostic' || E'\nsecond line');
SELECT is((SELECT message FROM partman.partman_audit WHERE audit_id = :null_parent_message_audit),
    'parent '' diagnostic' || E'\nsecond line',
    'Messages: parent-only diagnostic handles a NULL original message');

-- Cleanup: autonomous records survive rollback, so remove steps before their parents.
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
SELECT ok(coalesce(array_length(dblink.dblink_get_connections(), 1), 0) = 0,
    'Success and failure: no named connections remain');

SELECT * FROM finish();
