CREATE FUNCTION @extschema@._partman_fail_audit(
    p_audit_id bigint
    , p_step_id bigint
    , p_message text
) RETURNS integer
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_numrows integer;
BEGIN
    IF p_audit_id IS NULL THEN
        RAISE EXCEPTION 'Audit requires a non-NULL audit_id'
            USING ERRCODE = 'not_null_violation';
    END IF;

    UPDATE @extschema@.partman_audit
    SET status = 'FAILED'
        , end_time = clock_timestamp()
        , message = CASE
            WHEN p_step_id IS NULL AND p_message IS NOT NULL THEN
                CASE WHEN message IS NULL THEN p_message ELSE message || E'\n' || p_message END
            ELSE message
        END
    WHERE audit_id = p_audit_id;

    GET DIAGNOSTICS v_numrows = ROW_COUNT;
    IF v_numrows = 0 THEN
        RAISE EXCEPTION 'Audit record with audit_id % does not exist', p_audit_id
            USING ERRCODE = 'no_data_found';
    ELSIF v_numrows <> 1 THEN
        RAISE EXCEPTION 'Audit failure affected % rows instead of one', v_numrows;
    END IF;

    IF p_step_id IS NOT NULL THEN
        UPDATE @extschema@.partman_audit_step
        SET status = 'CRITICAL'
            , message = coalesce(p_message, message)
            , step_time = clock_timestamp()
        WHERE step_id = p_step_id
            AND audit_id = p_audit_id;

        GET DIAGNOSTICS v_numrows = ROW_COUNT;
        IF v_numrows = 0 THEN
            PERFORM 1
            FROM @extschema@.partman_audit_step
            WHERE step_id = p_step_id;

            IF FOUND THEN
                RAISE EXCEPTION 'Audit step with step_id % does not belong to audit_id %', p_step_id, p_audit_id
                    USING ERRCODE = 'foreign_key_violation';
            ELSE
                RAISE EXCEPTION 'Audit step with step_id % does not exist', p_step_id
                    USING ERRCODE = 'no_data_found';
            END IF;
        ELSIF v_numrows <> 1 THEN
            RAISE EXCEPTION 'Audit step failure affected % rows instead of one', v_numrows;
        END IF;
    END IF;

    RETURN 1;
END
$$;

CREATE FUNCTION @extschema@.partman_fail_audit(
    p_audit_id bigint
    , p_step_id bigint DEFAULT NULL
    , p_message text DEFAULT NULL
    , p_from_exception boolean DEFAULT false
) RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_result integer;
    v_dblink_schema text;
    v_remote_query text;
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_fail_audit() must be executed through the Greengage coordinator';
    END IF;

    SELECT n.nspname INTO v_dblink_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'dblink';

    IF v_dblink_schema IS NULL THEN
        RAISE EXCEPTION 'The dblink extension is required for audit';
    END IF;

    v_remote_query := format(
        'SELECT @extschema@._partman_fail_audit(%L, %L, %L)'
        , p_audit_id
        , p_step_id
        , p_message
    );

    EXECUTE format(
        'SELECT result FROM %I.dblink(%L, %L, true) AS t (result integer)'
        , v_dblink_schema
        , @extschema@._partman_audit_conninfo()
        , v_remote_query
    ) INTO STRICT v_result;

    IF v_result IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Audit failure returned an invalid result: %', v_result;
    END IF;
EXCEPTION WHEN OTHERS THEN
    IF coalesce(p_from_exception, false) THEN
        RAISE WARNING 'partman_fail_audit() could not record failure: %', SQLERRM;
        RETURN;
    END IF;
    RAISE;
END
$$;
