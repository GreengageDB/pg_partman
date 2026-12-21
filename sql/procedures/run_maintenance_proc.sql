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
v_audit_id              bigint;
v_err_context           text;
v_err_detail            text;
v_err_message           text;
v_err_parent            text;
v_err_sqlstate          text;
v_error                 boolean := false;
v_parent_table          text;
v_sql                   text;
v_step_id               bigint;

BEGIN

v_adv_lock := pg_catalog.pg_try_advisory_lock(hashtext('pg_partman run_maintenance_proc'));
IF v_adv_lock = false THEN
    RAISE NOTICE 'Advisory lock notice (pg_partman run_maintenance_proc): Partman maintenance procedure already running or another session has not released its advisory lock.';
    RETURN;
END IF;

IF pg_catalog.pg_is_in_recovery() THEN
    RAISE DEBUG 'pg_partmain maintenance procedure called on replica. Doing nothing.';
    RETURN;
END IF;

FOR v_parent_table IN
    SELECT parent_table
    FROM @extschema@.part_config
    WHERE undo_in_progress = false
    AND automatic_maintenance = 'on'
    ORDER BY maintenance_order ASC NULLS LAST
LOOP
/*
 * Run maintenance with a commit between each partition set
 */
    BEGIN
        v_sql := pg_catalog.format('SELECT %s.run_maintenance(%L, p_jobmon := %L',
            '@extschema@', v_parent_table, p_jobmon);

        IF p_analyze IS NOT NULL THEN
            v_sql := v_sql || pg_catalog.format(', p_analyze := %L', p_analyze);
        END IF;

        v_sql := v_sql || ')';

        RAISE DEBUG 'v_sql run_maintenance_proc: %', v_sql;

        EXECUTE v_sql;
    EXCEPTION
        WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS
                v_err_message = MESSAGE_TEXT,
                v_err_detail = PG_EXCEPTION_DETAIL,
                v_err_context = PG_EXCEPTION_CONTEXT,
                v_err_sqlstate = RETURNED_SQLSTATE;
            v_err_parent := v_parent_table;
            v_error := true;
    END;
    COMMIT;

    EXIT WHEN v_error;

    PERFORM pg_catalog.pg_sleep(p_wait);

END LOOP;

IF v_error THEN
    SELECT @extschema@.partman_add_audit('PARTMAN RUN MAINTENANCE', v_err_parent) INTO v_audit_id;
    SELECT @extschema@.partman_add_audit_step(v_audit_id, pg_catalog.format('Maintenance failed on parent table: %s', v_err_parent)) INTO v_step_id;
    PERFORM @extschema@.partman_fail_audit(
        v_audit_id
        , v_step_id
        , p_message => pg_catalog.format('%s
CONTEXT: %s
DETAIL: %s', v_err_message, coalesce(v_err_context, ''), coalesce(v_err_detail, ''))
        , p_from_exception => false
    );
    COMMIT;

    PERFORM pg_catalog.pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));

    RAISE EXCEPTION USING
        MESSAGE = v_err_message,
        ERRCODE = v_err_sqlstate,
        DETAIL = coalesce(v_err_detail, ''),
        HINT = pg_catalog.format('pg_partman run_maintenance failed on parent table: %s', v_err_parent);
END IF;

PERFORM pg_catalog.pg_advisory_unlock(hashtext('pg_partman run_maintenance_proc'));
END
$$;
