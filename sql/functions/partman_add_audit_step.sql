CREATE FUNCTION @extschema@._partman_add_audit_step(
    p_audit_id bigint
    , p_message text
) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_step_id bigint;
BEGIN
    IF p_audit_id IS NULL THEN
        RAISE EXCEPTION 'Audit step requires a non-NULL audit_id'
            USING ERRCODE = 'not_null_violation';
    END IF;

    PERFORM 1
    FROM @extschema@.partman_audit
    WHERE audit_id = p_audit_id
    FOR KEY SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Audit record with audit_id % does not exist', p_audit_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    INSERT INTO @extschema@.partman_audit_step (
        audit_id
        , message
        , status
        , step_time
    ) VALUES (
        p_audit_id
        , p_message
        , 'PENDING'
        , clock_timestamp()
    )
    RETURNING step_id INTO v_step_id;

    RETURN v_step_id;
END
$$;

CREATE FUNCTION @extschema@.partman_add_audit_step(
    p_audit_id bigint
    , p_message text
) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_step_id bigint;
    v_dblink_schema text;
    v_remote_query text;
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_add_audit_step() must be executed through the Greengage coordinator';
    END IF;

    SELECT n.nspname INTO v_dblink_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'dblink';

    IF v_dblink_schema IS NULL THEN
        RAISE EXCEPTION 'The dblink extension is required for audit';
    END IF;

    v_remote_query := format('SELECT @extschema@._partman_add_audit_step(%L, %L)', p_audit_id, p_message);

    EXECUTE format(
        'SELECT step_id FROM %I.dblink(%L, %L, true) AS t (step_id bigint)'
        , v_dblink_schema
        , @extschema@._partman_audit_conninfo()
        , v_remote_query
    ) INTO STRICT v_step_id;

    IF v_step_id IS NULL THEN
        RAISE EXCEPTION 'Audit operation returned a NULL step_id';
    END IF;

    RETURN v_step_id;
END
$$;
