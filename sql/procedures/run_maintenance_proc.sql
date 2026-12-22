CREATE PROCEDURE @extschema@.run_maintenance_proc(
    p_wait int DEFAULT 0
    -- Keep these defaults in sync with `run_maintenance`!
    , p_analyze boolean DEFAULT false
    , p_jobmon boolean DEFAULT true
)
    LANGUAGE plpgsql
    AS $$
DECLARE

v_adv_lock              boolean;
v_err_context           text;
v_err_detail            text;
v_err_hint              text;
v_err_message           text;
v_err_parent            text;
v_err_sqlstate          text;
v_error                 boolean;
v_failure_message       text;
v_job_id                bigint;
v_log_error             text;
v_parent_table          text;
v_parent_tables         text[];
v_step_id               bigint;

BEGIN

IF pg_catalog.pg_is_in_recovery() THEN
    RAISE DEBUG 'pg_partmain maintenance procedure called on replica. Doing nothing.';
    RETURN;
END IF;

v_adv_lock := pg_catalog.pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc'));
IF v_adv_lock = false THEN
    RAISE NOTICE 'Advisory lock notice (pg_partman run_maintenance_proc): Partman maintenance procedure already running or another session has not released its advisory lock.';
    RETURN;
END IF;

SELECT pg_catalog.array_agg(parent_table ORDER BY maintenance_order ASC NULLS LAST, parent_table ASC)
INTO v_parent_tables
FROM @extschema@.part_config
WHERE undo_in_progress = false
AND automatic_maintenance = 'on';

FOREACH v_parent_table IN ARRAY coalesce(v_parent_tables, ARRAY[]::text[])
LOOP
/*
 * Run maintenance with a commit between each partition set
 */
    v_error := false;
    v_err_context := NULL;
    v_err_detail := NULL;
    v_err_hint := NULL;
    v_err_message := NULL;
    v_err_parent := NULL;
    v_err_sqlstate := NULL;

    BEGIN
        PERFORM @extschema@.run_maintenance(
            p_parent_table := v_parent_table
            , p_analyze := p_analyze
            , p_jobmon := p_jobmon
        );
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS
            v_err_message = MESSAGE_TEXT,
            v_err_detail = PG_EXCEPTION_DETAIL,
            v_err_hint = PG_EXCEPTION_HINT,
            v_err_context = PG_EXCEPTION_CONTEXT,
            v_err_sqlstate = RETURNED_SQLSTATE;

        v_err_parent := v_parent_table;
        v_error := true;
    END;

    IF v_error AND p_jobmon THEN
        v_failure_message := pg_catalog.format(
            'Maintenance failed for parent table: %s
SQLSTATE: %s
MESSAGE: %s
DETAIL: %s
HINT: %s
CONTEXT: %s'
            , v_err_parent
            , v_err_sqlstate
            , v_err_message
            , v_err_detail
            , v_err_hint
            , v_err_context
        );

        BEGIN
            v_job_id := @extschema@.partman_add_audit('PARTMAN RUN MAINTENANCE', v_err_parent);
            v_step_id := @extschema@.partman_add_audit_step(v_job_id, v_failure_message);
            PERFORM @extschema@.partman_update_audit_step(v_step_id, 'CRITICAL', v_failure_message);
            PERFORM @extschema@.partman_fail_audit(v_job_id);
        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_log_error = MESSAGE_TEXT;
            RAISE WARNING 'Failed to record maintenance error: %', v_log_error;
        END;
    END IF;

    COMMIT;

    IF v_error THEN
        PERFORM pg_catalog.pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));
        RAISE EXCEPTION USING
            ERRCODE = v_err_sqlstate,
            MESSAGE = v_err_message,
            DETAIL = v_err_detail,
            HINT = pg_catalog.format(
                'pg_partman run_maintenance failed on parent table: %s%s'
                , v_err_parent
                , CASE WHEN v_err_hint IS NULL THEN '' ELSE E'\nOriginal hint: ' || v_err_hint END
            );
    END IF;

    PERFORM pg_catalog.pg_sleep(p_wait);

END LOOP;

PERFORM pg_catalog.pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));
END
$$;
